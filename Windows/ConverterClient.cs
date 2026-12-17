using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;

namespace ReadingPenConverter;

internal sealed record Identification(string Format, string Device, string Version, string Detail,
    bool RequiresGameExport, string? ReusableTemplate = null);
internal sealed record SourceFile(string Path, Identification? Identification, string? Error);

internal sealed record ConversionEvent(string Kind, string Message, int Index, int Total,
    string? Source, string[]? Outputs, int Succeeded, int Failed, string? LogPath, bool Isolated = false);

internal static class ConverterClient
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    public static async Task<SourceFile[]> IdentifyAsync(string[] paths)
    {
        var json = await RunAsync(["identify"], paths);
        var files = JsonSerializer.Deserialize<SourceFile[]>(json, Json);
        if (files == null || files.Any(file => string.IsNullOrWhiteSpace(file.Path)))
            throw new InvalidDataException("识别结果缺少源文件路径。");
        return files;
    }

    public static async Task<ConversionEvent> ConvertAsync(IEnumerable<string> arguments, string[] paths,
        Action<ConversionEvent> update)
    {
        ConversionEvent? summary = null;
        await RunAsync(arguments, paths, line =>
        {
            var entry = JsonSerializer.Deserialize<ConversionEvent>(line, Json);
            if (entry == null || string.IsNullOrEmpty(entry.Kind) || string.IsNullOrEmpty(entry.Message))
                throw new InvalidDataException("无法读取转换日志。");
            if (entry.Kind == "summary") summary = entry;
            update(entry);
        });
        return summary ?? throw new InvalidDataException("转换程序未返回最终结果，请检查输出目录和日志。");
    }

    // Pass the expanded queue on stdin so a large folder never hits the Windows command-line limit.
    private static async Task<string> RunAsync(IEnumerable<string> arguments, string[] paths, Action<string>? onLine = null)
    {
        string root = AppContext.BaseDirectory;
        string converter = Path.Combine(root, "penconvert.exe");
        if (!File.Exists(converter))
            throw new IOException("找不到转换程序。请重新解压完整的 Windows 构建包。");
        var info = new ProcessStartInfo(converter)
        {
            WorkingDirectory = root,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var arg in arguments) info.ArgumentList.Add(arg);
        info.ArgumentList.Add("--paths-stdin");

        using var process = Process.Start(info) ?? throw new InvalidOperationException("无法启动转换程序。");
        var readError = process.StandardError.ReadToEndAsync();
        var send = SendPathsAsync(process.StandardInput, paths);
        var output = new StringBuilder();
        Exception? protocolError = null;
        while (await process.StandardOutput.ReadLineAsync() is { } line)
        {
            if (onLine == null) output.AppendLine(line);
            else if (protocolError == null && !string.IsNullOrWhiteSpace(line))
            {
                // Keep both pipes draining even if one payload is malformed.
                try { onLine(line); }
                catch (Exception error) { protocolError = error; }
            }
        }
        await process.WaitForExitAsync();
        var errorText = (await readError).Trim();
        try { await send; }
        catch (IOException) when (process.ExitCode != 0) { /* Prefer the converter's diagnostic below. */ }
        if (process.ExitCode != 0)
            throw new InvalidOperationException(errorText.Length == 0
                ? $"转换程序退出（代码 {process.ExitCode}）。" : errorText);
        if (protocolError != null)
            throw new InvalidDataException($"读取转换结果失败。{protocolError.Message}", protocolError);
        return output.ToString();
    }

    private static async Task SendPathsAsync(StreamWriter input, string[] paths)
    {
        await using (input)
            await input.WriteAsync(JsonSerializer.Serialize(paths)).ConfigureAwait(false);
    }
}
