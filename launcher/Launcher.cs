// Xbox One HDD Tool launcher
// ---------------------------------------------------------------------------------------------
// A small native Windows front end for XboxHddTool.ps1:
//   * The manifest asks for administrator rights once, at launch, so the script never has to
//     relaunch itself (the relaunch was the main cause of "it didn't start, try again").
//   * PowerShell runs with no console window at all, not even a flash.
//   * The script is embedded in this .exe, so the same file works as a single-file portable
//     app and as the program installed by the MSI.
//   * If PowerShell fails before the window appears, the error is shown instead of nothing.
// Built with Mono's mcs or the .NET Framework csc; targets .NET Framework 4.x (in every
// Windows 10 and 11 install).

using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle("Xbox One HDD Tool")]
[assembly: AssemblyProduct("Xbox One HDD Tool")]
[assembly: AssemblyDescription("Upgrade, build and repair Xbox One internal hard drives")]
[assembly: AssemblyVersion("@VERSION@.0")]
[assembly: AssemblyFileVersion("@VERSION@.0")]

namespace XboxHddTool
{
    static class Program
    {
        const string AppName = "Xbox One HDD Tool";
        const string Version = "@VERSION@";
        const string ScriptResource = "XboxHddTool.ps1";

        [STAThread]
        static int Main(string[] args)
        {
            try
            {
                string script = ExtractScript();
                string powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
                if (!File.Exists(powershell))
                {
                    Fail("Windows PowerShell wasn't found at " + powershell + ". It is part of Windows 10 and 11; it may have been removed by a system tweak tool.");
                    return 1;
                }

                var psi = new ProcessStartInfo(powershell,
                    "-NoProfile -NoLogo -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"" + script + "\"");
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.RedirectStandardError = true;
                psi.RedirectStandardOutput = true;
                psi.WorkingDirectory = Path.GetDirectoryName(script);
                psi.EnvironmentVariables["XBOXHDD_LAUNCHER"] = Application.ExecutablePath;

                using (var p = Process.Start(psi))
                {
                    // Drain both streams so PowerShell can never block on a full pipe
                    var stderr = p.StandardError.ReadToEndAsync();
                    var stdout = p.StandardOutput.ReadToEndAsync();
                    p.WaitForExit();
                    // Exit code 2 means the script already showed its own error message
                    if (p.ExitCode != 0 && p.ExitCode != 2)
                    {
                        string detail = (stderr.Result ?? "").Trim();
                        if (detail.Length == 0) detail = (stdout.Result ?? "").Trim();
                        if (detail.Length > 1500) detail = "..." + detail.Substring(detail.Length - 1500);
                        string log = Path.Combine(AppDataDir(), @"logs\startup.log");
                        Fail("The tool stopped unexpectedly (exit code " + p.ExitCode + ").\n\n" +
                             (detail.Length > 0 ? detail + "\n\n" : "") +
                             "A startup trace is saved at:\n" + log);
                    }
                    return p.ExitCode;
                }
            }
            catch (Exception ex)
            {
                Fail("The tool couldn't start:\n\n" + ex.Message);
                return 1;
            }
        }

        static string AppDataDir()
        {
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "XboxHddTool");
        }

        // Writes the embedded script to a per-version folder (only when missing or changed) and returns its path
        static string ExtractScript()
        {
            byte[] data;
            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(ScriptResource))
            {
                if (s == null) throw new InvalidOperationException("This copy of the tool is damaged (the script is missing). Download it again.");
                using (var ms = new MemoryStream()) { s.CopyTo(ms); data = ms.ToArray(); }
            }
            string hash;
            using (var sha = SHA256.Create()) hash = BitConverter.ToString(sha.ComputeHash(data)).Replace("-", "").Substring(0, 12);

            string dir = Path.Combine(AppDataDir(), "app", Version + "-" + hash);
            string path = Path.Combine(dir, ScriptResource);
            Directory.CreateDirectory(dir);
            if (!File.Exists(path) || !SameBytes(path, data))
            {
                string tmp = path + ".tmp";
                File.WriteAllBytes(tmp, data);
                if (File.Exists(path)) File.Delete(path);
                File.Move(tmp, path);
            }
            return path;
        }

        static bool SameBytes(string path, byte[] data)
        {
            try
            {
                byte[] existing = File.ReadAllBytes(path);
                if (existing.Length != data.Length) return false;
                for (int i = 0; i < data.Length; i++) if (existing[i] != data[i]) return false;
                return true;
            }
            catch { return false; }
        }

        static void Fail(string message)
        {
            MessageBox.Show(message, AppName, MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }
}
