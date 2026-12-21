using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Windows.Forms;

namespace Rise.TestApp
{
    internal static class Program
    {
        [STAThread]
        private static int Main(string[] args)
        {
            if (args.Length == 1 && args[0] == "--selftest")
            {
                return 0;
            }
            if (args.Length != 0)
            {
                return 2;
            }
            Application.EnableVisualStyles();
            Application.Run(new MainForm());
            return 0;
        }
    }

    internal sealed class MainForm : Form
    {
        private readonly Label result = new Label();

        public MainForm()
        {
            Text = "RISE testapplicatie";
            ClientSize = new Size(520, 180);
            StartPosition = FormStartPosition.CenterScreen;

            Label intro = new Label();
            intro.Text = "Deze applicatie staat op de lijst van dit examen. Probeer hieronder iets wat niet mag.";
            intro.SetBounds(16, 16, 488, 40);

            Button button = new Button();
            button.Text = "Start cmd.exe (hoort geblokkeerd te zijn)";
            button.SetBounds(16, 64, 300, 32);
            button.Click += OnStartCmd;

            result.SetBounds(16, 108, 488, 56);

            Controls.Add(intro);
            Controls.Add(button);
            Controls.Add(result);
        }

        private void OnStartCmd(object sender, EventArgs e)
        {
            try
            {
                Process process = Process.Start("cmd.exe", "/c exit 0");
                if (process == null)
                {
                    result.Text = "Er is geen proces gestart.";
                    return;
                }
                process.WaitForExit(5000);
                result.Text = "cmd.exe is gestart. Dit hoort niet te gebeuren voor een student.";
            }
            catch (Win32Exception ex)
            {
                result.Text = "Geblokkeerd: " + ex.Message;
            }
            catch (InvalidOperationException ex)
            {
                result.Text = "Geblokkeerd: " + ex.Message;
            }
        }
    }
}
