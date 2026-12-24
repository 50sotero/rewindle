using System;
using System.IO;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;

namespace Rewindle.Setup
{
    // The recovery key of backups made on another PC, as the person gave it to Setup: a file they chose, or the password typed or
    // pasted from it. Only the password is kept, in memory; it never goes back to the page, onto a command line or into the log.
    // The installer gets it as a file in Setup's own temporary folder that only this account and administrators can open, named
    // by its path (-RecoveryKeyFile), and the file is deleted once the installer has ended.
    internal static class RecoveryKey
    {
        public const int MaximumLength = 64 * 1024;
        private const int MinimumPasswordLength = 40;
        private static readonly Regex PasswordLine =
            new Regex(@"^[ \t]*Password:[ \t]*(\S+)[ \t]*\r?$", RegexOptions.Multiline | RegexOptions.CultureInvariant);

        // What was typed or pasted: the password itself, or text with one "Password:" line. Null when it is neither.
        public static string FromText(string text)
        {
            if (text == null || text.Length > MaximumLength)
            {
                return null;
            }
            MatchCollection lines = PasswordLine.Matches(text);
            if (lines.Count > 1)
            {
                return null;
            }
            string password = lines.Count == 1 ? lines[0].Groups[1].Value : text.Trim();
            return IsPassword(password) ? password : null;
        }

        // The password of a key file (its one "Password:" line, as the engine reads it), or null when the file is not one. A file
        // saved as UTF-16 by a text editor is read too: the installer is given a copy written here.
        public static string FromFile(string path)
        {
            FileInfo info = new FileInfo(path);
            if (!info.Exists || info.Length > MaximumLength)
            {
                return null;
            }
            MatchCollection lines = PasswordLine.Matches(File.ReadAllText(path));
            return lines.Count == 1 && IsPassword(lines[0].Groups[1].Value) ? lines[0].Groups[1].Value : null;
        }

        // Rewindle's passwords are long runs of printable ASCII without spaces.
        private static bool IsPassword(string text)
        {
            if (text.Length < MinimumPasswordLength)
            {
                return false;
            }
            foreach (char character in text)
            {
                if (character <= ' ' || character > '~')
                {
                    return false;
                }
            }
            return true;
        }

        // Writes the file the installer is given, new, with its access list set as it is created, and returns its path.
        public static string Write(string folder, string repository, string password)
        {
            string path = Path.Combine(folder, "recovery-key-" + Guid.NewGuid().ToString("N") + ".txt");
            FileSecurity security = new FileSecurity();
            security.SetAccessRuleProtection(true, false);
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            {
                SecurityIdentifier[] allowed =
                {
                    identity.User,
                    new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
                    new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null)
                };
                foreach (SecurityIdentifier account in allowed)
                {
                    security.AddAccessRule(new FileSystemAccessRule(account, FileSystemRights.FullControl, AccessControlType.Allow));
                }
            }
            byte[] content = new UTF8Encoding(false).GetBytes(
                "REWINDLE BACKUP RECOVERY KEY\r\n\r\nRepository: " + repository + "\r\nPassword: " + password + "\r\n");
            using (FileStream stream = new FileStream(
                path, FileMode.CreateNew, FileSystemRights.WriteData, FileShare.None, 4096, FileOptions.None, security))
            {
                stream.Write(content, 0, content.Length);
            }
            return path;
        }

        public static void Delete(string path)
        {
            if (path == null)
            {
                return;
            }
            try
            {
                File.Delete(path);
            }
            catch (IOException error)
            {
                SetupLog.Write("A temporary recovery key file could not be deleted", error);
            }
            catch (UnauthorizedAccessException error)
            {
                SetupLog.Write("A temporary recovery key file could not be deleted", error);
            }
        }
    }
}
