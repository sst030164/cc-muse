// WebGLBuilder.cs
//
// SampleHouseBuilder.Run が生成したシーン（Assets/Scenes/SampleHouse.unity）を WebGL としてビルドする Editor スクリプト。
// GUI 操作を前提とせず、バッチ実行（-executeMethod WebGLBuilder.Run）から呼び出す。
//
// 実行例（Muse。Unity Editor は必ず unity-run 経由で実行し、リポジトリ内の unity/ ではなく検証用コピーで実行する）:
//   /home/hatch/bin/unity-run -batchmode -nographics -quit \
//     -projectPath /home/hatch/workspace/tests/cc-muse/unity-repo-test \
//     -buildTarget WebGL \
//     -logFile /home/hatch/workspace/logs/cc-muse/unity/webgl_build.log \
//     -executeMethod WebGLBuilder.Run \
//     -webglOutput /home/hatch/workspace/output/cc-muse/unity/sample-house-webgl
//
// 事前条件: 同じプロジェクトで SampleHouseBuilder.Run を先に実行し、シーンを生成しておくこと。
//
// 終了コード（SampleHouseBuilder の 2〜7 と重ならないよう 20 番台を使う。198 はライセンス無効時のため使わない）:
//   0   成功
//   1   想定外のエラー
//   2   引数が不正（-webglOutput の値がない、相対パス、プロジェクト内やルートを指している など）
//   20  シーンが存在しない
//   21  シーンを Unity で読み込めない
//   22  WebGL Build Support が利用できない
//   23  ビルドターゲットを WebGL に切り替えられない
//   24  ビルドが失敗した（BuildReport の result が Succeeded 以外）
//   25  必要な成果物が存在しない
//   26  成果物の配置（既存成果物との入れ替え）に失敗した
//
// 再実行・失敗時の扱い:
//   - ビルドは出力先と同じ親ディレクトリの一時ディレクトリ（.<出力先名>.staging/<出力先名>/）に行う。
//     成果物のファイル名（Build/<出力先名>.loader.js など）は出力先のフォルダ名から決まるため、
//     一時ディレクトリでも最終的な出力先と同じフォルダ名でビルドする。
//   - ビルドと成果物の確認が成功した場合だけ、既存の出力先を .<出力先名>.previous に退避してから入れ替え、
//     入れ替えに成功したら退避したものを削除する。失敗した場合は既存の成果物をそのまま残す。
//   - 一時ディレクトリと退避ディレクトリは名前が固定で、実行のたびに作り直し・削除するため、残骸は増えない。
//   - ビルド設定（PlayerSettings.WebGL）は実行時に API で設定し、ビルド後に元の値へ戻す（ProjectSettings を書き換えたままにしない）。

using System;
using System.IO;
using System.Linq;
using UnityEditor;
using UnityEditor.Build.Reporting;
using UnityEditor.SceneManagement;
using UnityEngine;
using UnityEngine.SceneManagement;

public static class WebGLBuilder
{
    public const string OutputArgName = "-webglOutput";
    public const string DefaultOutputPath = "/home/hatch/workspace/output/cc-muse/unity/sample-house-webgl";
    public const string ScenePath = "Assets/Scenes/SampleHouse.unity";

    const string LogPrefix = "[WebGLBuilder] ";

    const int ExitUnexpected = 1;
    const int ExitInvalidArgument = 2;
    const int ExitSceneNotFound = 20;
    const int ExitSceneUnreadable = 21;
    const int ExitWebGLUnavailable = 22;
    const int ExitSwitchTargetFailed = 23;
    const int ExitBuildFailed = 24;
    const int ExitArtifactMissing = 25;
    const int ExitOutputReplaceFailed = 26;

    const int MaxLoggedBuildMessages = 30;

    sealed class BuildException : Exception
    {
        public readonly int ExitCode;

        public BuildException(int exitCode, string message) : base(message)
        {
            ExitCode = exitCode;
        }
    }

    /// <summary>ビルド中だけ変更する WebGL 設定の、変更前の値。</summary>
    sealed class SavedWebGLSettings
    {
        public bool ThreadsSupport;
        public WebGLCompressionFormat CompressionFormat;
        public WebGLLinkerTarget LinkerTarget;
        public bool DecompressionFallback;
    }

    /// <summary>
    /// -executeMethod WebGLBuilder.Run から呼び出すエントリポイント。
    /// バッチモードでは処理結果に応じた終了コードで Editor を終了する。
    /// </summary>
    public static void Run()
    {
        int exitCode = 0;

        if (Application.isBatchMode)
        {
            Application.SetStackTraceLogType(LogType.Log, StackTraceLogType.None);
            Application.SetStackTraceLogType(LogType.Warning, StackTraceLogType.None);
        }

        try
        {
            Log("開始");
            string outputPath = ResolveOutputPath();
            Build(outputPath);
            Log("成功: " + outputPath + " に WebGL 成果物を出力しました");
        }
        catch (BuildException e)
        {
            exitCode = e.ExitCode;
            LogError(e.Message + "（終了コード " + exitCode + "）");
        }
        catch (Exception e)
        {
            exitCode = ExitUnexpected;
            LogError("想定外のエラーが発生しました（終了コード " + exitCode + "）: " + e);
        }

        if (Application.isBatchMode)
        {
            EditorApplication.Exit(exitCode);
        }
    }

    static void Build(string outputPath)
    {
        // 1. シーンの存在と読み込みを確認
        VerifyScene();

        // 2. WebGL Build Support の確認とビルドターゲットの切り替え
        EnsureWebGLTarget();

        // 3. 一時ディレクトリを用意（前回の残骸があれば削除）
        string outputName = Path.GetFileName(outputPath);
        string parent = Path.GetDirectoryName(outputPath);
        string stagingRoot = Path.Combine(parent, "." + outputName + ".staging");
        string stagingOutput = Path.Combine(stagingRoot, outputName);
        string backupPath = Path.Combine(parent, "." + outputName + ".previous");

        Directory.CreateDirectory(parent);
        RestoreOrRemoveLeftoverBackup(outputPath, backupPath);
        DeleteDirectoryIfExists(stagingRoot, "前回の一時ディレクトリ");
        Directory.CreateDirectory(stagingRoot);

        // 4. ビルド（WebGL 設定はビルド中だけ変更し、終わったら元に戻す）
        SavedWebGLSettings saved = ApplyWebGLSettings();
        BuildReport report;
        try
        {
            report = RunBuildPlayer(stagingOutput);
        }
        finally
        {
            RestoreWebGLSettings(saved);
        }

        // 5. 結果の確認（失敗時は一時ディレクトリを削除し、既存の成果物には触れない）
        try
        {
            LogReport(report);
            if (report.summary.result != BuildResult.Succeeded)
            {
                throw new BuildException(ExitBuildFailed,
                    "WebGL ビルドが失敗しました（result " + report.summary.result + "）。既存の成果物は変更していません");
            }

            VerifyArtifacts(stagingOutput, outputName);
        }
        catch
        {
            DeleteDirectoryIfExists(stagingRoot, "失敗したビルドの一時ディレクトリ");
            throw;
        }

        // 6. 既存の成果物と入れ替え
        ReplaceOutput(stagingOutput, outputPath, backupPath);
        DeleteDirectoryIfExists(stagingRoot, "一時ディレクトリ");

        LogDirectorySize("成果物", outputPath);
    }

    // ------------------------------------------------------------------
    // 入力
    // ------------------------------------------------------------------

    static string ResolveOutputPath()
    {
        string[] args = Environment.GetCommandLineArgs();
        int index = Array.IndexOf(args, OutputArgName);
        string path;
        string source;

        if (index < 0)
        {
            path = DefaultOutputPath;
            source = "既定値";
        }
        else if (index + 1 >= args.Length || args[index + 1].StartsWith("-", StringComparison.Ordinal))
        {
            throw new BuildException(ExitInvalidArgument, OutputArgName + " の値（出力先の絶対パス）が指定されていません");
        }
        else
        {
            path = args[index + 1];
            source = "コマンドライン引数 " + OutputArgName;
        }

        if (!Path.IsPathRooted(path))
        {
            throw new BuildException(ExitInvalidArgument, "出力先は絶対パスで指定してください: " + path);
        }

        string fullPath = Path.GetFullPath(path).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        string name = Path.GetFileName(fullPath);
        string parent = Path.GetDirectoryName(fullPath);
        if (string.IsNullOrEmpty(name) || string.IsNullOrEmpty(parent))
        {
            throw new BuildException(ExitInvalidArgument, "出力先にルートディレクトリは指定できません: " + path);
        }
        if (name.StartsWith(".", StringComparison.Ordinal))
        {
            throw new BuildException(ExitInvalidArgument, "出力先のフォルダ名を . で始めることはできません: " + fullPath);
        }

        // Unity プロジェクト内に出力すると、成果物がアセットとして取り込まれるため禁止する
        string projectRoot = Path.GetFullPath(Directory.GetParent(Application.dataPath).FullName)
            .TrimEnd(Path.DirectorySeparatorChar);
        if (IsSameOrInside(fullPath, projectRoot) || IsSameOrInside(projectRoot, fullPath))
        {
            throw new BuildException(ExitInvalidArgument,
                "出力先に Unity プロジェクトの内部、またはプロジェクトを含むディレクトリは指定できません: " + fullPath);
        }

        Log("出力先（" + source + "）: " + fullPath);
        return fullPath;
    }

    static bool IsSameOrInside(string path, string directory)
    {
        return path == directory || path.StartsWith(directory + Path.DirectorySeparatorChar, StringComparison.Ordinal);
    }

    // ------------------------------------------------------------------
    // 事前確認
    // ------------------------------------------------------------------

    static void VerifyScene()
    {
        string projectRoot = Directory.GetParent(Application.dataPath).FullName;
        string sceneFullPath = Path.Combine(projectRoot, ScenePath);
        if (!File.Exists(sceneFullPath))
        {
            throw new BuildException(ExitSceneNotFound,
                "シーンが存在しません: " + ScenePath + "。先に SampleHouseBuilder.Run を実行してシーンを生成してください");
        }

        if (AssetDatabase.LoadAssetAtPath<SceneAsset>(ScenePath) == null)
        {
            throw new BuildException(ExitSceneUnreadable, "シーンをアセットとして読み込めません: " + ScenePath);
        }

        Scene scene;
        try
        {
            scene = EditorSceneManager.OpenScene(ScenePath, OpenSceneMode.Single);
        }
        catch (Exception e)
        {
            throw new BuildException(ExitSceneUnreadable, "シーンを開けません: " + ScenePath + ": " + e.Message);
        }

        if (!scene.IsValid() || !scene.isLoaded)
        {
            throw new BuildException(ExitSceneUnreadable, "シーンを開けません: " + ScenePath);
        }

        GameObject[] roots = scene.GetRootGameObjects();
        if (roots.Length == 0)
        {
            throw new BuildException(ExitSceneUnreadable, "シーンにオブジェクトがありません: " + ScenePath);
        }

        Log("シーンを確認しました: " + ScenePath + "（ルートオブジェクト " + roots.Length + " 個: "
            + string.Join(", ", roots.Select(r => r.name)) + "）");
    }

    static void EnsureWebGLTarget()
    {
        if (!BuildPipeline.IsBuildTargetSupported(BuildTargetGroup.WebGL, BuildTarget.WebGL))
        {
            throw new BuildException(ExitWebGLUnavailable,
                "WebGL Build Support が利用できません（Unity Editor に WebGL モジュールがインストールされているか確認してください）");
        }

        if (EditorUserBuildSettings.activeBuildTarget == BuildTarget.WebGL)
        {
            Log("ビルドターゲット: WebGL（切り替え不要）");
            return;
        }

        Log("ビルドターゲットを " + EditorUserBuildSettings.activeBuildTarget + " から WebGL に切り替えます"
            + "（起動時に -buildTarget WebGL を指定すると切り替えを省略できます）");
        bool switched = EditorUserBuildSettings.SwitchActiveBuildTarget(BuildTargetGroup.WebGL, BuildTarget.WebGL);
        if (!switched || EditorUserBuildSettings.activeBuildTarget != BuildTarget.WebGL)
        {
            throw new BuildException(ExitSwitchTargetFailed,
                "ビルドターゲットを WebGL に切り替えられませんでした（現在 " + EditorUserBuildSettings.activeBuildTarget + "）");
        }
        Log("ビルドターゲットを WebGL に切り替えました");
    }

    // ------------------------------------------------------------------
    // ビルド設定
    // ------------------------------------------------------------------

    static SavedWebGLSettings ApplyWebGLSettings()
    {
        var saved = new SavedWebGLSettings
        {
            ThreadsSupport = PlayerSettings.WebGL.threadsSupport,
            CompressionFormat = PlayerSettings.WebGL.compressionFormat,
            LinkerTarget = PlayerSettings.WebGL.linkerTarget,
            DecompressionFallback = PlayerSettings.WebGL.decompressionFallback,
        };

        PlayerSettings.WebGL.threadsSupport = false;
        PlayerSettings.WebGL.compressionFormat = WebGLCompressionFormat.Disabled;
        PlayerSettings.WebGL.linkerTarget = WebGLLinkerTarget.Wasm;
        PlayerSettings.WebGL.decompressionFallback = false;

        Log("WebGL 設定: threadsSupport " + PlayerSettings.WebGL.threadsSupport
            + "、compressionFormat " + PlayerSettings.WebGL.compressionFormat
            + "、linkerTarget " + PlayerSettings.WebGL.linkerTarget
            + "、decompressionFallback " + PlayerSettings.WebGL.decompressionFallback
            + "、Development Build 無効、Profiler 無効");
        return saved;
    }

    static void RestoreWebGLSettings(SavedWebGLSettings saved)
    {
        PlayerSettings.WebGL.threadsSupport = saved.ThreadsSupport;
        PlayerSettings.WebGL.compressionFormat = saved.CompressionFormat;
        PlayerSettings.WebGL.linkerTarget = saved.LinkerTarget;
        PlayerSettings.WebGL.decompressionFallback = saved.DecompressionFallback;
        Log("WebGL 設定をビルド前の値に戻しました");
    }

    // ------------------------------------------------------------------
    // ビルド
    // ------------------------------------------------------------------

    static BuildReport RunBuildPlayer(string locationPath)
    {
        var options = new BuildPlayerOptions
        {
            scenes = new[] { ScenePath },
            locationPathName = locationPath,
            target = BuildTarget.WebGL,
            targetGroup = BuildTargetGroup.WebGL,
            // Development Build・Profiler 接続・Deep Profiling などは指定しない（すべて無効）
            options = BuildOptions.None,
        };

        Log("BuildPipeline.BuildPlayer を開始します: " + locationPath);
        BuildReport report = BuildPipeline.BuildPlayer(options);
        if (report == null)
        {
            throw new BuildException(ExitBuildFailed, "BuildPipeline.BuildPlayer が BuildReport を返しませんでした");
        }
        return report;
    }

    static void LogReport(BuildReport report)
    {
        BuildSummary summary = report.summary;
        Log("BuildReport: result " + summary.result
            + "、処理時間 " + summary.totalTime.TotalSeconds.ToString("F1", System.Globalization.CultureInfo.InvariantCulture) + " 秒"
            + "、エラー " + summary.totalErrors + " 件"
            + "、警告 " + summary.totalWarnings + " 件"
            + "、サイズ " + FormatBytes((long)summary.totalSize)
            + "、出力先 " + summary.outputPath);

        int logged = 0;
        foreach (BuildStep step in report.steps)
        {
            foreach (BuildStepMessage message in step.messages)
            {
                if (message.type != LogType.Error && message.type != LogType.Exception)
                {
                    continue;
                }
                if (logged >= MaxLoggedBuildMessages)
                {
                    Log("  （以降のエラーメッセージは省略。Unity のログを参照してください）");
                    return;
                }
                LogError("  ビルドエラー（" + step.name + "）: " + message.content);
                logged++;
            }
        }
    }

    // ------------------------------------------------------------------
    // 成果物
    // ------------------------------------------------------------------

    static void VerifyArtifacts(string outputPath, string outputName)
    {
        // 圧縮 Disabled・ファイル名のハッシュ化なしの場合の WebGL 成果物
        string[] required =
        {
            "index.html",
            "Build/" + outputName + ".loader.js",
            "Build/" + outputName + ".framework.js",
            "Build/" + outputName + ".data",
            "Build/" + outputName + ".wasm",
        };

        string[] missing = required
            .Where(r => !File.Exists(Path.Combine(outputPath, r)) || new FileInfo(Path.Combine(outputPath, r)).Length == 0)
            .ToArray();
        if (missing.Length > 0)
        {
            throw new BuildException(ExitArtifactMissing,
                "必要な成果物が存在しないか空です: " + string.Join(", ", missing) + "（" + outputPath + "）");
        }

        foreach (string file in required)
        {
            Log("  成果物: " + file + "（" + FormatBytes(new FileInfo(Path.Combine(outputPath, file)).Length) + "）");
        }
    }

    /// <summary>
    /// 一時ディレクトリの成果物を出力先へ移す。既存の出力先は退避し、成功したら削除する。
    /// 移動に失敗した場合は退避した成果物を元に戻す。
    /// </summary>
    static void ReplaceOutput(string stagingOutput, string outputPath, string backupPath)
    {
        bool hadPrevious = Directory.Exists(outputPath);
        try
        {
            if (hadPrevious)
            {
                Directory.Move(outputPath, backupPath);
                Log("既存の成果物を退避しました: " + backupPath);
            }
            Directory.Move(stagingOutput, outputPath);
        }
        catch (Exception e)
        {
            if (hadPrevious && !Directory.Exists(outputPath) && Directory.Exists(backupPath))
            {
                try
                {
                    Directory.Move(backupPath, outputPath);
                    Log("退避した既存の成果物を元に戻しました: " + outputPath);
                }
                catch (Exception restoreError)
                {
                    LogError("退避した既存の成果物を元に戻せませんでした（" + backupPath + " に残っています）: " + restoreError.Message);
                }
            }
            throw new BuildException(ExitOutputReplaceFailed, "成果物を出力先に配置できませんでした: " + outputPath + ": " + e.Message);
        }

        if (hadPrevious)
        {
            DeleteDirectoryIfExists(backupPath, "退避した以前の成果物");
        }
    }

    /// <summary>前回の実行が入れ替え途中で中断した場合に残る退避ディレクトリを処理する。</summary>
    static void RestoreOrRemoveLeftoverBackup(string outputPath, string backupPath)
    {
        if (!Directory.Exists(backupPath))
        {
            return;
        }

        if (!Directory.Exists(outputPath))
        {
            // 出力先がなく退避だけが残っている: 以前の成果物を出力先に戻す
            Directory.Move(backupPath, outputPath);
            LogWarning("前回の実行で退避したままの成果物を出力先に戻しました: " + outputPath);
        }
        else
        {
            DeleteDirectoryIfExists(backupPath, "前回の実行で残った退避ディレクトリ");
        }
    }

    static void DeleteDirectoryIfExists(string path, string label)
    {
        if (Directory.Exists(path))
        {
            Directory.Delete(path, true);
            Log(label + "を削除しました: " + path);
        }
    }

    // ------------------------------------------------------------------
    // ユーティリティ
    // ------------------------------------------------------------------

    static void LogDirectorySize(string label, string path)
    {
        FileInfo[] files = new DirectoryInfo(path).GetFiles("*", SearchOption.AllDirectories);
        long total = files.Sum(f => f.Length);
        Log(label + "のサイズ: " + FormatBytes(total) + "（" + files.Length + " ファイル）");
    }

    static string FormatBytes(long bytes)
    {
        return string.Format(System.Globalization.CultureInfo.InvariantCulture,
            "{0:F2} MB（{1} bytes）", bytes / (1024.0 * 1024.0), bytes);
    }

    static void Log(string message)
    {
        Debug.Log(LogPrefix + message);
    }

    static void LogWarning(string message)
    {
        Debug.LogWarning(LogPrefix + message);
    }

    static void LogError(string message)
    {
        Debug.LogError(LogPrefix + "ERROR: " + message);
    }
}
