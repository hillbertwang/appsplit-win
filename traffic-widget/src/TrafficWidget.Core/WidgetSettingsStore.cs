using System.Text;
using System.Text.Json;

namespace TrafficWidget.Core;

public sealed class WidgetSettingsStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    private readonly string _filePath;

    public WidgetSettingsStore(string filePath)
    {
        _filePath = filePath;
    }

    public WidgetUserSettings Load()
    {
        try
        {
            if (!File.Exists(_filePath))
            {
                return new WidgetUserSettings();
            }

            string raw = File.ReadAllText(_filePath, Encoding.UTF8);
            var settings = JsonSerializer.Deserialize<WidgetUserSettings>(raw, JsonOptions) ?? new WidgetUserSettings();
            settings.Opacity = Math.Clamp(settings.Opacity, 0.35, 1.0);
            return settings;
        }
        catch
        {
            return new WidgetUserSettings();
        }
    }

    public bool Save(WidgetUserSettings settings)
    {
        try
        {
            settings.Opacity = Math.Clamp(settings.Opacity, 0.35, 1.0);
            string? dir = Path.GetDirectoryName(_filePath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            string json = JsonSerializer.Serialize(settings, JsonOptions);
            string tempPath = _filePath + ".tmp";
            File.WriteAllText(tempPath, json, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
            File.Move(tempPath, _filePath, overwrite: true);
            return true;
        }
        catch
        {
            return false;
        }
    }
}
