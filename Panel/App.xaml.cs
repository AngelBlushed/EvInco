using System.Windows;
using System.Windows.Threading;

namespace EvIncoPanel;

// qualifie : System.Windows.Forms est aussi importe, et definit une Application
public partial class App : System.Windows.Application
{
    protected override void OnStartup(StartupEventArgs e)
    {
        // Une exception non rattrapee dans un outil de securite ne doit pas
        // disparaitre en silence : on la montre, et on continue si possible.
        DispatcherUnhandledException += (_, args) =>
        {
            MessageBox.Show(args.Exception.Message, "EvInco — erreur inattendue",
                MessageBoxButton.OK, MessageBoxImage.Error);
            args.Handled = true;
        };
        base.OnStartup(e);
    }
}
