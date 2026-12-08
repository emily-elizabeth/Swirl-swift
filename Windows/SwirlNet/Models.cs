using System;
using System.Collections.Generic;
using System.Linq;

namespace Swirl.Core
{
    public sealed class ServerInfo
    {
        public string AppVersion { get; set; }
        public string ProtocolVersion { get; set; }
        public string Name { get; set; }
        public string Description { get; set; }
        public DateTime? StartTime { get; set; }
        public int FilesCount { get; set; }
        public long FilesSize { get; set; }
    }

    public sealed class User
    {
        public uint Id { get; set; }
        public bool Idle { get; set; }
        public bool Admin { get; set; }
        public int Icon { get; set; }
        public string Nick { get; set; }
        public string Login { get; set; }
        public string Ip { get; set; }
        public string Host { get; set; }
        public string Status { get; set; }
        public byte[] Image { get; set; }

        internal static User From(WiredMessage m)
        {
            // 302 / 310: chat, user, idle, admin, icon, nick, login, ip, host, status, image
            return new User
            {
                Id = m.Id(1), Idle = m.Bool(2), Admin = m.Bool(3), Icon = m.Int(4),
                Nick = m[5], Login = m[6], Ip = m[7], Host = m[8], Status = m[9],
                Image = Base64(m[10]),
            };
        }

        internal static byte[] Base64(string text)
        {
            if (string.IsNullOrEmpty(text)) return null;
            try { return Convert.FromBase64String(text); }
            catch (FormatException) { return null; }
        }
    }

    public enum ChatLineKind { Say, Action, Event, Broadcast }

    public sealed class ChatLine
    {
        public DateTime Date { get; set; }
        public ChatLineKind Kind { get; set; }
        public string Nick { get; set; }
        public uint UserId { get; set; }
        public string Text { get; set; }
    }

    public sealed class Topic
    {
        public string Nick { get; set; }
        public string Login { get; set; }
        public DateTime? Date { get; set; }
        public string Text { get; set; }
    }

    public sealed class ChatRoom
    {
        public uint Id { get; }
        public List<User> Users { get; } = new List<User>();
        public List<ChatLine> Lines { get; } = new List<ChatLine>();
        public Topic Topic { get; set; }
        public int Unread { get; set; }

        public ChatRoom(uint id) { Id = id; }

        public bool IsPublic => Id == Wired.PublicChat;
        public User User(uint id) => Users.FirstOrDefault(u => u.Id == id);
    }

    public sealed class NewsPost
    {
        public string Nick { get; set; }
        public DateTime? Date { get; set; }
        public string Text { get; set; }
    }

    public sealed class PrivateMessage
    {
        public DateTime Date { get; set; }
        public bool Incoming { get; set; }
        public string Text { get; set; }
    }

    public sealed class Conversation
    {
        public uint UserId { get; set; }
        public string Nick { get; set; }
        public List<PrivateMessage> Messages { get; } = new List<PrivateMessage>();
        public int Unread { get; set; }
    }

    public sealed class Invitation
    {
        public uint Chat { get; set; }
        public uint FromUser { get; set; }
        public string FromNick { get; set; }
    }

    public enum FileKind { File = 0, Directory = 1, Uploads = 2, DropBox = 3 }

    public static class FileKindExtensions
    {
        public static bool IsFolder(this FileKind kind) => kind != FileKind.File;

        public static string Label(this FileKind kind)
        {
            switch (kind)
            {
                case FileKind.Directory: return "Folder";
                case FileKind.Uploads: return "Uploads Folder";
                case FileKind.DropBox: return "Drop Box";
                default: return "File";
            }
        }
    }

    public sealed class FileItem
    {
        public string Path { get; set; }
        public FileKind Kind { get; set; }
        /// <summary>Bytes for files, number of items for folders.</summary>
        public long Size { get; set; }
        public DateTime? Created { get; set; }
        public DateTime? Modified { get; set; }

        public string Name => WiredPath.Name(Path);

        /// <summary>Null when the path isn't one a file or folder can have (see <see cref="WiredPath.IsItemPath"/>).</summary>
        internal static FileItem From(WiredMessage m)
        {
            if (!WiredPath.IsItemPath(m[0])) return null;
            var kind = m.Int(1);
            return new FileItem
            {
                Path = m[0],
                Kind = kind >= 0 && kind <= 3 ? (FileKind)kind : FileKind.File,
                Size = m.Long(2),
                Created = m.Date(3),
                Modified = m.Date(4),
            };
        }
    }

    public sealed class DirectoryListing
    {
        public List<FileItem> Items { get; set; } = new List<FileItem>();
        public long FreeSpace { get; set; }
        public bool Loading { get; set; } = true;
    }

    public sealed class RemoteFileInfo
    {
        public string Path { get; set; }
        public FileKind Kind { get; set; }
        public long Size { get; set; }
        public DateTime? Created { get; set; }
        public DateTime? Modified { get; set; }
        public string Checksum { get; set; }
        public string Comment { get; set; }
    }

    public sealed class TransferStatus
    {
        public string Path { get; set; }
        public long Transferred { get; set; }
        public long Size { get; set; }
        public int Speed { get; set; }
    }

    public sealed class UserInfo
    {
        public uint Id { get; set; }
        public bool Idle { get; set; }
        public bool Admin { get; set; }
        public int Icon { get; set; }
        public string Nick { get; set; }
        public string Login { get; set; }
        public string Ip { get; set; }
        public string Host { get; set; }
        public string ClientVersion { get; set; }
        public string CipherName { get; set; }
        public int CipherBits { get; set; }
        public DateTime? LoginTime { get; set; }
        public DateTime? IdleTime { get; set; }
        public List<TransferStatus> Downloads { get; set; }
        public List<TransferStatus> Uploads { get; set; }
        public string Status { get; set; }
        public byte[] Image { get; set; }

        internal static UserInfo From(WiredMessage m)
        {
            return new UserInfo
            {
                Id = m.Id(0), Idle = m.Bool(1), Admin = m.Bool(2), Icon = m.Int(3),
                Nick = m[4], Login = m[5], Ip = m[6], Host = m[7],
                ClientVersion = m[8], CipherName = m[9], CipherBits = m.Int(10),
                LoginTime = m.Date(11), IdleTime = m.Date(12),
                Downloads = Transfers(m[13]), Uploads = Transfers(m[14]),
                Status = m[15], Image = User.Base64(m[16]),
            };
        }

        private static List<TransferStatus> Transfers(string field)
        {
            var result = new List<TransferStatus>();
            foreach (var record in field.Split(new[] { Wired.GSChar }, StringSplitOptions.RemoveEmptyEntries))
            {
                var p = record.Split(Wired.RSChar);
                if (p.Length < 4) continue;
                long transferred, size; int speed;
                long.TryParse(p[1], out transferred);
                long.TryParse(p[2], out size);
                int.TryParse(p[3], out speed);
                result.Add(new TransferStatus { Path = p[0], Transferred = transferred, Size = size, Speed = speed });
            }
            return result;
        }
    }

    /// <summary>The privilege mask, RFC 2 §2.9, in wire order.</summary>
    public enum PrivilegeKey
    {
        GetUserInfo, Broadcast, PostNews, ClearNews, Download, Upload, UploadAnywhere,
        CreateFolders, AlterFiles, DeleteFiles, ViewDropBoxes, CreateAccounts, EditAccounts,
        DeleteAccounts, ElevatePrivileges, KickUsers, BanUsers, CannotBeKicked,
        DownloadSpeed, UploadSpeed, DownloadLimit, UploadLimit, ChangeTopic,
    }

    public sealed class Privileges
    {
        public const int Count = 23;
        private readonly int[] values = new int[Count];

        public Privileges() { }

        public Privileges(IEnumerable<string> fields)
        {
            int i = 0;
            foreach (var f in fields)
            {
                if (i >= Count) break;
                int v;
                values[i++] = int.TryParse(f, out v) ? v : 0;
            }
        }

        public int this[PrivilegeKey key]
        {
            get { return values[(int)key]; }
            set { values[(int)key] = value; }
        }

        public bool Has(PrivilegeKey key) => values[(int)key] != 0;

        public Privileges Clone()
        {
            var p = new Privileges();
            Array.Copy(values, p.values, Count);
            return p;
        }

        internal string[] Fields => values.Select(v => v.ToString()).ToArray();

        public static IEnumerable<PrivilegeKey> All => Enum.GetValues(typeof(PrivilegeKey)).Cast<PrivilegeKey>();

        public static bool IsNumeric(PrivilegeKey key)
        {
            return key == PrivilegeKey.DownloadSpeed || key == PrivilegeKey.UploadSpeed ||
                   key == PrivilegeKey.DownloadLimit || key == PrivilegeKey.UploadLimit;
        }

        public static string Label(PrivilegeKey key)
        {
            switch (key)
            {
                case PrivilegeKey.GetUserInfo: return "Get user info";
                case PrivilegeKey.Broadcast: return "Broadcast";
                case PrivilegeKey.PostNews: return "Post news";
                case PrivilegeKey.ClearNews: return "Clear news";
                case PrivilegeKey.Download: return "Download";
                case PrivilegeKey.Upload: return "Upload";
                case PrivilegeKey.UploadAnywhere: return "Upload anywhere";
                case PrivilegeKey.CreateFolders: return "Create folders";
                case PrivilegeKey.AlterFiles: return "Move & change files";
                case PrivilegeKey.DeleteFiles: return "Delete files";
                case PrivilegeKey.ViewDropBoxes: return "View drop boxes";
                case PrivilegeKey.CreateAccounts: return "Create accounts";
                case PrivilegeKey.EditAccounts: return "Edit accounts";
                case PrivilegeKey.DeleteAccounts: return "Delete accounts";
                case PrivilegeKey.ElevatePrivileges: return "Elevate privileges";
                case PrivilegeKey.KickUsers: return "Kick users";
                case PrivilegeKey.BanUsers: return "Ban users";
                case PrivilegeKey.CannotBeKicked: return "Cannot be kicked";
                case PrivilegeKey.DownloadSpeed: return "Download speed (bytes/s, 0 = no limit)";
                case PrivilegeKey.UploadSpeed: return "Upload speed (bytes/s, 0 = no limit)";
                case PrivilegeKey.DownloadLimit: return "Downloads at once (0 = no limit)";
                case PrivilegeKey.UploadLimit: return "Uploads at once (0 = no limit)";
                case PrivilegeKey.ChangeTopic: return "Change topic";
                default: return key.ToString();
            }
        }
    }

    /// <summary>A user or group account as read from / sent to the server.</summary>
    public sealed class AccountSpec
    {
        public string Name { get; set; } = "";
        /// <summary>SHA-1 hex as stored on the server. Groups have none.</summary>
        public string Password { get; set; } = "";
        public string Group { get; set; } = "";
        public Privileges Privileges { get; set; } = new Privileges();
        public bool IsGroup { get; set; }
    }

    public enum TransferKind { Download, Upload }

    public enum TransferState { Preparing, Queued, Connecting, Running, Finished, Failed, Cancelled }

    public sealed class TransferItem
    {
        public Guid Id { get; } = Guid.NewGuid();
        public TransferKind Kind { get; set; }
        public string RemotePath { get; set; }
        /// <summary>Downloads: where the finished file goes. Uploads: the source file.</summary>
        public string LocalPath { get; set; }
        public long Size { get; set; }
        public long Offset { get; set; }
        public long Transferred { get; set; }
        public double Speed { get; set; }
        public TransferState State { get; set; } = TransferState.Preparing;
        public int QueuePosition { get; set; }
        public string Error { get; set; }

        public string Name => WiredPath.Name(RemotePath);

        public bool IsActive => State == TransferState.Preparing || State == TransferState.Queued ||
                                State == TransferState.Connecting || State == TransferState.Running;

        public double Progress => Size > 0 ? Math.Min(1.0, (double)Transferred / Size) : (State == TransferState.Finished ? 1 : 0);
    }

    /// <summary>Reconnecting: the connection dropped and Swirl is getting it back by itself.</summary>
    public enum ConnectionStatus { Disconnected, Connecting, Connected, Reconnecting, Failed }

    /// <summary>
    /// Connected: logged in, the first time and after each reconnect. UserJoined and
    /// UserLeft: someone else came into or left a chat, or the server when the chat
    /// is 1 (also when kicked or banned). Chat: a line someone else wrote in a chat.
    /// NewsPosted: a post that was added to the news while connected.
    /// </summary>
    public enum NotificationKind
    {
        PrivateMessage, Broadcast, Invitation, Error, Kicked, Disconnected,
        Connected, UserJoined, UserLeft, Chat, NewsPosted
    }

    /// <summary>
    /// What happened, for a UI that tells the user about it (with a dialog, a sound, …).
    /// The state it belongs to is already up to date when it is raised.
    /// </summary>
    public sealed class SessionNotification
    {
        public NotificationKind Kind { get; set; }
        /// <summary>The chat, for UserJoined, UserLeft and Chat.</summary>
        public uint Chat { get; set; }
        public uint UserId { get; set; }
        public string Nick { get; set; }
        public string Text { get; set; }
        public bool Banned { get; set; }
        public Invitation Invitation { get; set; }
    }
}
