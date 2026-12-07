using System;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Threading;
using System.Threading.Tasks;

namespace Swirl.Core
{
    internal static class Net
    {
        /// <summary>Connects to the first address of <paramref name="host"/> that answers.</summary>
        public static TcpClient Connect(string host, int port, int timeoutMs)
        {
            IPAddress[] addresses;
            IPAddress literal;
            if (IPAddress.TryParse(host, out literal)) addresses = new[] { literal };
            else addresses = Dns.GetHostAddresses(host);
            if (addresses.Length == 0) throw new IOException("Couldn't find the address of " + host + ".");
            return Connect(addresses, port, timeoutMs);
        }

        /// <summary>Connects to the first of <paramref name="addresses"/> that answers.</summary>
        public static TcpClient Connect(IPAddress[] addresses, int port, int timeoutMs)
        {
            Exception last = null;
            foreach (var address in addresses)
            {
                var client = new TcpClient(address.AddressFamily) { NoDelay = true };
                try
                {
                    var task = client.ConnectAsync(address, port);
                    if (!task.Wait(timeoutMs)) throw new TimeoutException("The connection timed out.");
                    return client;
                }
                catch (Exception e)
                {
                    last = e is AggregateException ae && ae.InnerException != null ? ae.InnerException : e;
                    client.Close();
                }
            }
            throw last ?? new IOException("Couldn't connect.");
        }

        /// <summary>
        /// Wired servers use self-signed certificates, so there's nothing to check them
        /// against; the connection is still encrypted.
        /// </summary>
        public static SslStream StartTls(TcpClient client, string host)
        {
            var ssl = new SslStream(client.GetStream(), false, (sender, cert, chain, errors) => true);
            // SslProtocols.None = let Windows pick, which includes TLS 1.2 (and TLS 1.0
            // for classic servers, where the system still allows it).
            ssl.AuthenticateAsClient(host, null, SslProtocols.None, false);
            return ssl;
        }
    }

    /// <summary>The control connection. Raises events on its own reader thread.</summary>
    internal sealed class ControlConnection
    {
        private TcpClient client;
        private SslStream ssl;
        private readonly object writeLock = new object();
        private int closed;

        public event Action<WiredMessage> MessageReceived;
        public event Action<Exception> Closed;

        /// <summary>
        /// The address the server was reached at, once the connection is up.
        /// A name can stand for several addresses, and a transfer has to go
        /// to the server this connection is with.
        /// </summary>
        public IPAddress RemoteAddress => remoteAddress;
        private volatile IPAddress remoteAddress;

        public Task ConnectAsync(string host, int port)
        {
            return Task.Run(() =>
            {
                // Close() may come while the connection is still being made and
                // find nothing to close yet, so it is looked for after each step.
                var tcp = Net.Connect(host, port, 15000);
                client = tcp;
                // Close() sets the client's socket to null.
                var remote = tcp.Client?.RemoteEndPoint as IPEndPoint;
                remoteAddress = remote?.Address;
                if (Volatile.Read(ref closed) != 0)
                {
                    try { tcp.Close(); } catch { }
                    return;
                }
                var stream = Net.StartTls(tcp, host);
                ssl = stream;
                if (Volatile.Read(ref closed) != 0)
                {
                    try { stream.Dispose(); } catch { }
                    try { tcp.Close(); } catch { }
                    return;
                }
                var reader = new Thread(ReadLoop) { IsBackground = true, Name = "Wired control" };
                reader.Start();
            });
        }

        public void Send(string name, params string[] fields)
        {
            var stream = ssl;
            if (stream == null || closed != 0) return;
            var bytes = Wired.EncodeCommand(name, fields);
            try
            {
                lock (writeLock)
                {
                    stream.Write(bytes, 0, bytes.Length);
                    stream.Flush();
                }
            }
            catch (Exception e) when (e is IOException || e is ObjectDisposedException || e is InvalidOperationException)
            {
                Shutdown(e);
            }
        }

        public void Close()
        {
            Shutdown(null, notify: false);
        }

        private void ReadLoop()
        {
            var buffer = new byte[64 * 1024];
            var pending = new byte[64 * 1024];
            int pendingCount = 0;
            Exception error = null;
            try
            {
                while (true)
                {
                    int read = ssl.Read(buffer, 0, buffer.Length);
                    if (read <= 0) break;
                    if (pendingCount + read > pending.Length)
                    {
                        if (pendingCount + read > 64 * 1024 * 1024) throw new IOException("The server sent an oversized message.");
                        Array.Resize(ref pending, Math.Max(pending.Length * 2, pendingCount + read));
                    }
                    Buffer.BlockCopy(buffer, 0, pending, pendingCount, read);
                    int scanFrom = pendingCount;
                    pendingCount += read;

                    int start = 0;
                    while (true)
                    {
                        int eot = Array.IndexOf(pending, Wired.EOT, Math.Max(start, scanFrom), pendingCount - Math.Max(start, scanFrom));
                        if (eot < 0) break;
                        var message = WiredMessage.Parse(pending, start, eot - start);
                        start = eot + 1;
                        if (message != null) MessageReceived?.Invoke(message);
                    }
                    if (start > 0)
                    {
                        Buffer.BlockCopy(pending, start, pending, 0, pendingCount - start);
                        pendingCount -= start;
                    }
                }
            }
            catch (Exception e)
            {
                error = e;
            }
            Shutdown(error);
        }

        private void Shutdown(Exception error, bool notify = true)
        {
            if (Interlocked.Exchange(ref closed, 1) != 0) return;
            try { ssl?.Dispose(); } catch { }
            try { client?.Close(); } catch { }
            if (notify) Closed?.Invoke(error);
        }
    }

    /// <summary>One connection to the transfer port (control port + 1) for a single file.</summary>
    internal sealed class DataConnection
    {
        private volatile bool cancelled;
        private volatile TcpClient client;

        public bool Cancelled => cancelled;

        public void Cancel()
        {
            cancelled = true;
            try { client?.Close(); } catch { }
        }

        private SslStream Open(IPAddress address, string host, int port, string key)
        {
            client = Net.Connect(new[] { address }, port, 15000);
            if (cancelled)
            {
                // Cancel() found no connection to close while this one was being made.
                try { client.Close(); } catch { }
                throw new OperationCanceledException();
            }
            var ssl = Net.StartTls(client, host);
            var command = Wired.EncodeCommand("TRANSFER", new[] { key });
            ssl.Write(command, 0, command.Length);
            ssl.Flush();
            return ssl;
        }

        /// <summary>Receives <paramref name="expected"/> bytes into the partial file, starting at <paramref name="offset"/>.</summary>
        public Task DownloadAsync(IPAddress address, string host, int port, string key, string partialPath, long offset, long expected, Action<long> progress)
        {
            return Task.Run(() =>
            {
                using (var file = new FileStream(partialPath, FileMode.OpenOrCreate, FileAccess.Write, FileShare.Read))
                {
                    file.SetLength(offset);
                    file.Seek(offset, SeekOrigin.Begin);
                    using (var ssl = Open(address, host, port, key))
                    {
                        var buffer = new byte[64 * 1024];
                        long received = 0;
                        while (received < expected)
                        {
                            int read;
                            try { read = ssl.Read(buffer, 0, (int)Math.Min(buffer.Length, expected - received)); }
                            catch (Exception) when (cancelled) { throw new OperationCanceledException(); }
                            if (read <= 0) break;
                            file.Write(buffer, 0, read);
                            received += read;
                            progress(read);
                        }
                        if (cancelled) throw new OperationCanceledException();
                        if (received < expected) throw new IOException("The transfer was interrupted.");
                    }
                }
            });
        }

        /// <summary>Sends <paramref name="remaining"/> bytes of the local file from <paramref name="offset"/>.</summary>
        public Task UploadAsync(IPAddress address, string host, int port, string key, string localPath, long offset, long remaining, Action<long> progress)
        {
            return Task.Run(() =>
            {
                using (var file = new FileStream(localPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                using (var ssl = Open(address, host, port, key))
                {
                    file.Seek(offset, SeekOrigin.Begin);
                    var buffer = new byte[64 * 1024];
                    long sent = 0;
                    while (sent < remaining)
                    {
                        int read = file.Read(buffer, 0, (int)Math.Min(buffer.Length, remaining - sent));
                        if (read <= 0) throw new IOException("The local file got shorter during the upload.");
                        try { ssl.Write(buffer, 0, read); }
                        catch (Exception) when (cancelled) { throw new OperationCanceledException(); }
                        sent += read;
                        progress(read);
                    }
                    ssl.Flush();
                    // The server closes the connection once it has every byte.
                    client.ReceiveTimeout = 30000;
                    try { while (ssl.Read(buffer, 0, buffer.Length) > 0) { } }
                    catch (IOException) { }
                    catch (ObjectDisposedException) { }
                    if (cancelled) throw new OperationCanceledException();
                }
            });
        }
    }
}
