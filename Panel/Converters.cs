using System.Globalization;
using System.Windows;
using System.Windows.Data;
using System.Windows.Media;

namespace EvIncoPanel;

public sealed class BoolToVisibility : IValueConverter
{
    public object Convert(object v, Type t, object p, CultureInfo c)
        => v is true ? Visibility.Visible : Visibility.Collapsed;
    public object ConvertBack(object v, Type t, object p, CultureInfo c) => throw new NotSupportedException();
}

public sealed class LevelToBrush : IValueConverter
{
    public object Convert(object v, Type t, object p, CultureInfo c) => v switch
    {
        Level.Grave   => new SolidColorBrush(Color.FromRgb(0xF8, 0x51, 0x49)),
        Level.Suspect => new SolidColorBrush(Color.FromRgb(0xD2, 0x99, 0x22)),
        _             => new SolidColorBrush(Color.FromRgb(0x39, 0x41, 0x4D))
    };
    public object ConvertBack(object v, Type t, object p, CultureInfo c) => throw new NotSupportedException();
}

public sealed class OkToSymbol : IValueConverter
{
    public object Convert(object v, Type t, object p, CultureInfo c) => v is true ? "✓" : "✕";
    public object ConvertBack(object v, Type t, object p, CultureInfo c) => throw new NotSupportedException();
}

public sealed class OkToBrush : IValueConverter
{
    public object Convert(object v, Type t, object p, CultureInfo c) => v is true
        ? new SolidColorBrush(Color.FromRgb(0x3F, 0xB9, 0x50))
        : new SolidColorBrush(Color.FromRgb(0xF8, 0x51, 0x49));
    public object ConvertBack(object v, Type t, object p, CultureInfo c) => throw new NotSupportedException();
}
