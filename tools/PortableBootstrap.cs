using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace CodexPortableBootstrap
{
    internal static class Program
    {
        private const string PayloadName = "CodexPortable.Payload.zip";
        private const string DataDirectoryName = "codex-portable-multi-launcher";

        [STAThread]
        private static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new BootstrapForm());
        }

        internal static void PrepareAndLaunch(BootstrapForm form)
        {
            string dataRoot = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, DataDirectoryName);
            string logPath = Path.Combine(dataRoot, "app.log");
            Mutex mutex = null;
            bool ownsMutex = false;

            try
            {
                Directory.CreateDirectory(dataRoot);
                string mutexHash;
                using (SHA256 sha = SHA256.Create())
                    mutexHash = BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(dataRoot))).Replace("-", "").Substring(0, 16);
                mutex = new Mutex(false, "Local\\CodexPortableBootstrap_" + mutexHash);
                try { ownsMutex = mutex.WaitOne(TimeSpan.FromSeconds(30)); }
                catch (AbandonedMutexException) { ownsMutex = true; }
                if (!ownsMutex) throw new TimeoutException("另一个启动器正在准备文件，请稍后再试。");

                using (Stream payload = Assembly.GetExecutingAssembly().GetManifestResourceStream(PayloadName))
                {
                    if (payload == null) throw new InvalidOperationException("发行包缺少内置文件。");
                    using (ZipArchive archive = new ZipArchive(payload, ZipArchiveMode.Read, false))
                    {
                        int total = archive.Entries.Count;
                        for (int i = 0; i < total; i++)
                        {
                            ZipArchiveEntry entry = archive.Entries[i];
                            string destination = Path.GetFullPath(Path.Combine(dataRoot, entry.FullName));
                            string prefix = Path.GetFullPath(dataRoot) + Path.DirectorySeparatorChar;
                            if (!destination.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                                throw new InvalidDataException("发行包包含无效路径。");

                            if (entry.FullName.EndsWith("/", StringComparison.Ordinal))
                            {
                                Directory.CreateDirectory(destination);
                            }
                            else
                            {
                                string parent = Path.GetDirectoryName(destination);
                                if (!String.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                                using (Stream input = entry.Open())
                                using (FileStream output = new FileStream(destination, FileMode.Create, FileAccess.Write, FileShare.None))
                                    input.CopyTo(output);
                            }

                            form.SetProgress("正在准备启动文件（" + (i + 1).ToString() + "/" + total.ToString() + "）", i + 1, total);
                        }
                    }
                }

                File.AppendAllText(logPath, "[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "] [Bootstrap] Prepared launcher files." + Environment.NewLine, new UTF8Encoding(false));
                string managerScript = Path.Combine(dataRoot, "Manager.ps1");
                if (!File.Exists(managerScript)) throw new FileNotFoundException("管理器脚本未能解压。", managerScript);

                form.SetProgress("正在启动管理器…", 1, 1);
                string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "WindowsPowerShell\\v1.0\\powershell.exe");
                if (!File.Exists(powershell)) throw new FileNotFoundException("找不到 Windows PowerShell 5.1。", powershell);
                ProcessStartInfo start = new ProcessStartInfo();
                start.FileName = powershell;
                start.Arguments = "-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File " + Quote(managerScript);
                start.WorkingDirectory = dataRoot;
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                Process.Start(start);
                form.Close();
            }
            catch (Exception error)
            {
                try { File.AppendAllText(logPath, "[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "] [Bootstrap] " + error + Environment.NewLine, new UTF8Encoding(false)); }
                catch { }
                MessageBox.Show(form, "无法启动便携管理器：\r\n" + error.Message, "Codex Profile Manager", MessageBoxButtons.OK, MessageBoxIcon.Error);
                form.Close();
            }
            finally
            {
                if (ownsMutex && mutex != null) mutex.ReleaseMutex();
                if (mutex != null) mutex.Dispose();
            }
        }

        private static string Quote(string value)
        {
            return "\"" + value.Replace("\"", "\\\"") + "\"";
        }
    }

    internal sealed class BootstrapForm : Form
    {
        private readonly Label status;
        private readonly ProgressBar progress;
        private bool started;

        internal BootstrapForm()
        {
            Text = "Codex Profile Manager";
            StartPosition = FormStartPosition.CenterScreen;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            ShowInTaskbar = true;
            ClientSize = new Size(430, 142);
            BackColor = Color.FromArgb(243, 245, 249);
            Font = new Font("Segoe UI", 9F, FontStyle.Regular, GraphicsUnit.Point);
            try { Icon = Icon.ExtractAssociatedIcon(Assembly.GetExecutingAssembly().Location); }
            catch { }

            status = new Label();
            status.AutoSize = false;
            status.Location = new Point(22, 22);
            status.Size = new Size(386, 26);
            status.ForeColor = Color.FromArgb(38, 53, 76);
            status.Text = "正在准备便携启动器…";
            Controls.Add(status);

            progress = new ProgressBar();
            progress.Location = new Point(22, 62);
            progress.Size = new Size(386, 18);
            progress.Style = ProgressBarStyle.Continuous;
            Controls.Add(progress);

            Label hint = new Label();
            hint.AutoSize = false;
            hint.Location = new Point(22, 95);
            hint.Size = new Size(386, 22);
            hint.ForeColor = Color.FromArgb(122, 135, 154);
            hint.Text = "运行数据会保存在本程序旁的 codex-portable-multi-launcher 文件夹中。";
            Controls.Add(hint);

            Shown += delegate
            {
                if (started) return;
                started = true;
                BeginInvoke(new Action(delegate { Program.PrepareAndLaunch(this); }));
            };
        }

        internal void SetProgress(string text, int value, int maximum)
        {
            if (InvokeRequired)
            {
                BeginInvoke(new Action<string, int, int>(SetProgress), text, value, maximum);
                return;
            }
            status.Text = text;
            progress.Maximum = Math.Max(1, maximum);
            progress.Value = Math.Max(0, Math.Min(value, progress.Maximum));
            Refresh();
        }
    }
}
