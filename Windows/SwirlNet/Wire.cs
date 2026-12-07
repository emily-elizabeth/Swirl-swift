using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace Swirl.Core
{
    /// <summary>Wire-level constants and helpers for Wired 1.1 (Zanka Software RFC 2).</summary>
    public static class Wired
    {
        public const byte EOT = 0x04;
        public const byte FS = 0x1C;
        public const byte SP = 0x20;
        public const char FSChar = '\u001C';
        public const char GSChar = '\u001D';
        public const char RSChar = '\u001E';

        public const int DefaultPort = 2000;
        public const uint PublicChat = 1;
        public const int ChecksumLength = 1048576;
        public const string PartialSuffix = ".WiredTransfer";

        private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);

        public static string Hex(byte[] bytes)
        {
            var sb = new StringBuilder(bytes.Length * 2);
            foreach (var b in bytes) sb.Append(b.ToString("x2", CultureInfo.InvariantCulture));
            return sb.ToString();
        }

        public static string Sha1Hex(string text)
        {
            using (var sha = SHA1.Create())
                return Hex(sha.ComputeHash(Utf8.GetBytes(text)));
        }

        /// <summary>The "Wired checksum": SHA-1 of the first megabyte of a file.</summary>
        public static string Checksum(string path)
        {
            try
            {
                using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                using (var sha = SHA1.Create())
                {
                    var buffer = new byte[65536];
                    int remaining = ChecksumLength;
                    while (remaining > 0)
                    {
                        int read = stream.Read(buffer, 0, Math.Min(buffer.Length, remaining));
                        if (read <= 0) break;
                        sha.TransformBlock(buffer, 0, read, null, 0);
                        remaining -= read;
                    }
                    sha.TransformFinalBlock(new byte[0], 0, 0);
                    return Hex(sha.Hash);
                }
            }
            catch (IOException) { return ""; }
            catch (UnauthorizedAccessException) { return ""; }
        }

        public static long FileSize(string path)
        {
            try { return File.Exists(path) ? new FileInfo(path).Length : 0; }
            catch (IOException) { return 0; }
        }

        internal static byte[] EncodeCommand(string name, IList<string> fields)
        {
            var ms = new MemoryStream();
            var nameBytes = Utf8.GetBytes(name);
            ms.Write(nameBytes, 0, nameBytes.Length);
            if (fields != null && fields.Count > 0)
            {
                ms.WriteByte(SP);
                for (int i = 0; i < fields.Count; i++)
                {
                    if (i > 0) ms.WriteByte(FS);
                    // Control characters would break framing.
                    var clean = (fields[i] ?? "").Replace("\u0004", "").Replace("\u001C", "");
                    var bytes = Utf8.GetBytes(clean);
                    ms.Write(bytes, 0, bytes.Length);
                }
            }
            ms.WriteByte(EOT);
            return ms.ToArray();
        }

        internal static string Decode(byte[] bytes, int offset, int count)
        {
            return Utf8.GetString(bytes, offset, count);
        }
    }

    /// <summary>One message from the server: a three-digit code and its FS-separated fields.</summary>
    public sealed class WiredMessage
    {
        public int Code { get; }
        public string[] Fields { get; }

        public WiredMessage(int code, string[] fields)
        {
            Code = code;
            Fields = fields;
        }

        public string this[int index] => index < Fields.Length ? Fields[index] : "";

        public int Int(int i) { int v; return int.TryParse(this[i], NumberStyles.Integer, CultureInfo.InvariantCulture, out v) ? v : 0; }
        public uint Id(int i) { uint v; return uint.TryParse(this[i], NumberStyles.Integer, CultureInfo.InvariantCulture, out v) ? v : 0; }
        public long Long(int i) { long v; return long.TryParse(this[i], NumberStyles.Integer, CultureInfo.InvariantCulture, out v) ? v : 0; }
        public bool Bool(int i) => this[i] == "1";
        public DateTime? Date(int i) => WiredDate.Parse(this[i]);

        /// <summary>Parses one EOT-delimited frame (without the EOT).</summary>
        internal static WiredMessage Parse(byte[] buffer, int offset, int count)
        {
            if (count < 3) return null;
            int code;
            if (!int.TryParse(Wired.Decode(buffer, offset, 3), NumberStyles.Integer, CultureInfo.InvariantCulture, out code)) return null;
            var fields = new List<string>();
            if (count > 4 && buffer[offset + 3] == Wired.SP)
            {
                int start = offset + 4, end = offset + count;
                for (int i = start; i <= end; i++)
                {
                    if (i == end || buffer[i] == Wired.FS)
                    {
                        fields.Add(Wired.Decode(buffer, start, i - start));
                        start = i + 1;
                    }
                }
            }
            return new WiredMessage(code, fields.ToArray());
        }

        public override string ToString() => Code + " " + string.Join(" | ", Fields);
    }

    public static class WiredDate
    {
        public static DateTime? Parse(string text)
        {
            DateTimeOffset value;
            if (!string.IsNullOrEmpty(text) &&
                DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.None, out value))
                return value.LocalDateTime;
            return null;
        }
    }

    /// <summary>Paths are always "/a/b" style on the wire.</summary>
    public static class WiredPath
    {
        public static string Join(string dir, string name)
        {
            return string.IsNullOrEmpty(dir) || dir == "/" ? "/" + name : dir + "/" + name;
        }

        public static string[] Components(string path)
        {
            return path.Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
        }

        public static string Parent(string path)
        {
            var parts = Components(path);
            if (parts.Length <= 1) return "/";
            return "/" + string.Join("/", parts, 0, parts.Length - 1);
        }

        public static string Name(string path)
        {
            var parts = Components(path);
            return parts.Length == 0 ? "/" : parts[parts.Length - 1];
        }

        /// <summary>
        /// Whether a path sent by a server can name a file or folder: it has
        /// at least one component, it contains no NUL, and no component is
        /// "." or "..". Names from listings end up in local paths when
        /// downloading, so anything else is refused. Windows drops dots and
        /// spaces from the end of a name, so a component of nothing but dots
        /// and spaces would not name what it says and is refused as well.
        /// </summary>
        public static bool IsItemPath(string path)
        {
            var parts = Components(path);
            if (parts.Length == 0 || path.IndexOf('\0') >= 0) return false;
            foreach (var part in parts)
                if (part.TrimEnd('.', ' ').Length == 0) return false;
            return true;
        }
    }
}
