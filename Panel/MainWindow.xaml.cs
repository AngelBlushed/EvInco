using System.ComponentModel;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Forms = System.Windows.Forms;

namespace EvIncoPanel;

public partial class MainWindow : Window
{
    readonly MonitorService _monitor = new();
    readonly Forms.NotifyIcon _tray = new();
    List<SandboxAccount> _accounts = new();
    List<FolderEntry> _folders = new();
    bool _reallyClose;
    bool _busy;

    SandboxAccount Current => CbCompte.SelectedItem as SandboxAccount;

    public MainWindow()
    {
        InitializeComponent();
        ListeAlertes.ItemsSource = _monitor.Alerts;
        _monitor.Changed += () =>
        {
            GrilleProcessus.ItemsSource = null;
            GrilleProcessus.ItemsSource = _monitor.Processes;
            GrilleConnexions.ItemsSource = null;
            GrilleConnexions.ItemsSource = _monitor.Connections;
        };
        Loaded += (_, _) => Init();
    }

    // ------------------------------------------------------------- demarrage

    void Init()
    {
        SetupTray();
        _accounts = SandboxService.FindAccounts();
        CbCompte.ItemsSource = _accounts;

        if (_accounts.Count == 0)
        {
            Statut.Text = "Aucun compte secondaire trouvé. Créez-en un avec l'installeur EvInco.";
            BtnAppliquer.IsEnabled = false;
            return;
        }

        var suivi = SandboxService.TrackedAccount();
        var choix = _accounts.FirstOrDefault(a => a.Name.Equals(suivi, StringComparison.OrdinalIgnoreCase))
                    ?? _accounts.FirstOrDefault(a => !a.IsAdministrator)
                    ?? _accounts[0];
        CbCompte.SelectedItem = choix;          // declenche le rafraichissement
    }

    void SetupTray()
    {
        try
        {
            _tray.Icon = System.Drawing.Icon.ExtractAssociatedIcon(Environment.ProcessPath!);
            _tray.Text = "EvInco";
            _tray.Visible = false;
            _tray.DoubleClick += (_, _) => Restore();

            var menu = new Forms.ContextMenuStrip();
            menu.Items.Add("Ouvrir", null, (_, _) => Restore());
            menu.Items.Add(new Forms.ToolStripSeparator());
            menu.Items.Add("Quitter", null, (_, _) => { _reallyClose = true; Close(); });
            _tray.ContextMenuStrip = menu;
        }
        catch { /* sans icone de notification, le panneau reste utilisable */ }
    }

    void Restore()
    {
        Show();
        WindowState = WindowState.Normal;
        Activate();
        _tray.Visible = false;
    }

    // ---------------------------------------------------------- rafraichir

    void Refresh()
    {
        var acc = Current;
        if (acc is null) return;

        _folders = SandboxService.Scan(acc.Sid);
        ListeDossiers.ItemsSource = _folders;

        var sante = SandboxService.Health(acc);
        ListeSante.ItemsSource = sante;
        MajBouton();

        var soucis = sante.Count(c => !c.Ok);
        Pastille.Fill = soucis == 0
            ? (Brush)FindResource("Vert")
            : (Brush)FindResource(soucis > 1 ? "Rouge" : "Orange");

        var fermes = _folders.Count(f => f.WasBlocked);
        Statut.Text = $"« {acc.Name} »  ·  {fermes} dossier(s) fermé(s) sur {_folders.Count} repérés"
                    + (soucis == 0 ? "  ·  cloisonnement intact" : $"  ·  {soucis} point(s) à revoir dans l'onglet État");
    }

    void MajBouton()
    {
        var n = _folders.Count(f => f.IsDirty);
        BtnAppliquer.IsEnabled = n > 0 && !_busy;
        BtnAppliquer.Content = n > 0 ? $"Appliquer ({n})" : "Appliquer";
    }

    void CbCompte_Changed(object s, SelectionChangedEventArgs e) => Refresh();
    void Actualiser_Click(object s, RoutedEventArgs e) => Refresh();
    void Case_Change(object s, RoutedEventArgs e) => MajBouton();

    // ------------------------------------------------------------ navigation

    void Nav_Checked(object s, RoutedEventArgs e)
    {
        if (PageCloison is null) return;              // evenement tire pendant le chargement du XAML
        PageCloison.Visibility       = NavCloison.IsChecked == true       ? Visibility.Visible : Visibility.Collapsed;
        PageSurveillance.Visibility  = NavSurveillance.IsChecked == true  ? Visibility.Visible : Visibility.Collapsed;
        PageEtat.Visibility          = NavEtat.IsChecked == true          ? Visibility.Visible : Visibility.Collapsed;
        TitrePage.Text = NavCloison.IsChecked == true ? "Cloisonnement"
                       : NavSurveillance.IsChecked == true ? "Surveillance" : "État";
    }

    // -------------------------------------------------------- barre de titre

    void Titre_Drag(object s, MouseButtonEventArgs e)
    {
        if (e.ClickCount == 2) { Agrandir_Fenetre(s, e); return; }
        if (e.ButtonState == MouseButtonState.Pressed) DragMove();
    }

    void Reduire_Fenetre(object s, RoutedEventArgs e) => WindowState = WindowState.Minimized;

    void Agrandir_Fenetre(object s, RoutedEventArgs e)
        => WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;

    void Fermer_Fenetre(object s, RoutedEventArgs e) => Close();

    protected override void OnStateChanged(EventArgs e)
    {
        base.OnStateChanged(e);
        // Sans chrome Windows, une fenetre agrandie deborde sous la barre des
        // taches : on compense par une marge.
        Cadre.Margin = WindowState == WindowState.Maximized ? new Thickness(8) : new Thickness(0);
        BtnAgrandir.Content = WindowState == WindowState.Maximized ? "" : "";
    }

    // ------------------------------------------------------------- dossiers

    void Ajouter_Click(object s, RoutedEventArgs e)
    {
        using var dlg = new Forms.FolderBrowserDialog { Description = "Dossier à fermer au compte cloisonné" };
        if (dlg.ShowDialog() != Forms.DialogResult.OK) return;
        var path = dlg.SelectedPath;

        if (_folders.Any(f => f.Path.Equals(path, StringComparison.OrdinalIgnoreCase)))
        { Statut.Text = "Ce dossier est déjà dans la liste."; return; }

        var entry = new FolderEntry { Path = path, WasBlocked = false, IsBlocked = true };
        _folders.Insert(0, entry);
        ListeDossiers.ItemsSource = null;
        ListeDossiers.ItemsSource = _folders;
        MajBouton();
    }

    async void Appliquer_Click(object s, RoutedEventArgs e)
    {
        var acc = Current;
        if (acc is null) return;

        var todo = _folders.Where(f => f.IsDirty).ToList();
        if (todo.Count == 0) return;

        _busy = true; MajBouton();
        BtnAjouter.IsEnabled = BtnActualiser.IsEnabled = CbCompte.IsEnabled = false;

        var erreurs = new List<string>();
        foreach (var f in todo)
        {
            Statut.Text = (f.IsBlocked ? "Fermeture de " : "Réouverture de ") + f.Path +
                          "   (peut prendre plusieurs minutes sur un gros dossier)";
            var target = f;
            try
            {
                await Task.Run(() =>
                {
                    if (target.IsBlocked) SandboxService.Block(target.Path, acc.Sid);
                    else SandboxService.Unblock(target.Path, acc.Sid);
                });
                f.Commit();
            }
            catch (Exception ex) { erreurs.Add($"{f.Path} : {ex.Message}"); }
        }

        _busy = false;
        BtnAjouter.IsEnabled = BtnActualiser.IsEnabled = CbCompte.IsEnabled = true;
        ListeSante.ItemsSource = SandboxService.Health(acc);
        MajBouton();

        Statut.Text = erreurs.Count == 0
            ? $"{todo.Count} changement(s) appliqué(s)."
            : $"{todo.Count - erreurs.Count} appliqué(s), {erreurs.Count} en échec.";
        if (erreurs.Count > 0)
            MessageBox.Show(string.Join(Environment.NewLine, erreurs), "EvInco — échecs",
                MessageBoxButton.OK, MessageBoxImage.Warning);
    }

    // --------------------------------------------------------- surveillance

    void Surveiller_Click(object s, RoutedEventArgs e)
    {
        if (_monitor.Running) { _monitor.Stop(); BtnSurveiller.Content = "Démarrer"; return; }

        var acc = Current;
        if (acc is null) return;

        if (!_monitor.Start(acc.Name, out var why))
        {
            MessageBox.Show(why, "EvInco — surveillance", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        BtnSurveiller.Content = "Arrêter";
    }

    // ------------------------------------------------------------ fermeture

    protected override void OnClosing(CancelEventArgs e)
    {
        if (_reallyClose) { _monitor.Stop(); _tray.Visible = false; _tray.Dispose(); base.OnClosing(e); return; }
        e.Cancel = true;
        TexteFermeture.Text = _monitor.Running
            ? "La surveillance est en cours. Réduire la laisse tourner dans la zone de notification ; fermer l'arrête."
            : "Réduire garde EvInco dans la zone de notification, prêt à rouvrir.";
        Voile.Visibility = Visibility.Visible;
    }

    void Annuler_Click(object s, RoutedEventArgs e) => Voile.Visibility = Visibility.Collapsed;

    void Reduire_Click(object s, RoutedEventArgs e)
    {
        Voile.Visibility = Visibility.Collapsed;
        Hide();
        try
        {
            _tray.Visible = true;
            _tray.ShowBalloonTip(2500, "EvInco", "Toujours là, dans la zone de notification.", Forms.ToolTipIcon.Info);
        }
        catch { Show(); }                      // pas d'icone possible : on reste visible
    }

    void FermerVraiment_Click(object s, RoutedEventArgs e)
    {
        Voile.Visibility = Visibility.Collapsed;
        _reallyClose = true;
        Close();
    }
}
