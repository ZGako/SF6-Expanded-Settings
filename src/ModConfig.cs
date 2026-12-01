using System.Text.Json;
using System.Text.Json.Serialization;

namespace SF6_EXS;

[JsonSourceGenerationOptions(
    WriteIndented = true,
    PropertyNameCaseInsensitive = true,
    AllowTrailingCommas = true,
    ReadCommentHandling = JsonCommentHandling.Skip)]
[JsonSerializable(typeof(ModConfig))]
internal partial class ModConfigJsonContext : JsonSerializerContext
{
}

public class ModConfig
{
    private static readonly string ConfigFilePath =
        Path.Combine(ExpandedSettings.DirectoryPath, "SF6_ExpandedSettings_Config.json");

    public static ModConfig Instance { get; private set; } = new();

    // Settings
    public int BattleFramerate { get; set; } = 60;

    public static void Load()
    {
        try
        {
            if (File.Exists(ConfigFilePath))
            {
                var json = File.ReadAllText(ConfigFilePath);
                Instance = JsonSerializer.Deserialize(json, ModConfigJsonContext.Default.ModConfig) ?? new ModConfig();
            }
            else
            {
                Instance = new ModConfig();
            }

            // Save in case of new fields or no config present
            Save();
        }
        catch (Exception ex)
        {
            API.LogError($"Failed to load ModConfig, using defaults: {ex.Message}");
            Instance = new ModConfig();
        }
    }

    public static void Save()
    {
        if (Instance == null) return;

        try
        {
            var directory = Path.GetDirectoryName(ConfigFilePath);
            if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);

            var json = JsonSerializer.Serialize(Instance, ModConfigJsonContext.Default.ModConfig);
            File.WriteAllText(ConfigFilePath, json);
        }
        catch (Exception ex)
        {
            API.LogError($"Failed to save ModConfig: {ex.Message}");
        }
    }

    /// <summary>
    ///     Call this inside [PluginExitPoint] to release static references.
    /// </summary>
    public static void Clear()
    {
        Instance = null!;
    }
}

