// SampleHouseBuilder.cs
//
// Blender で生成した sample_house.fbx を取り込み、サンプルシーン（Assets/Scenes/SampleHouse.unity）を
// 自動生成する Editor スクリプト。GUI 操作を前提とせず、バッチ実行（-executeMethod）から呼び出す。
//
// 実行例（Muse。Unity Editor は必ず unity-run 経由で実行する。
//         リポジトリ内の unity/ は直接開かず、検証用コピーで実行する。手順は README.md を参照）:
//   /home/hatch/bin/unity-run -batchmode -nographics -quit \
//     -projectPath /home/hatch/workspace/tests/cc-muse/unity-repo-test \
//     -logFile /home/hatch/workspace/logs/cc-muse/unity/sample_house_builder.log \
//     -executeMethod SampleHouseBuilder.Run \
//     -sampleHouseFbx /home/hatch/workspace/output/cc-muse/blender/sample-house/sample_house.fbx
//
// FBX の入力パスは、コマンドライン引数 -sampleHouseFbx <path> または環境変数 SAMPLE_HOUSE_FBX で指定する
// （両方ある場合はコマンドライン引数を優先）。
//
// 終了コード:
//   0  成功
//   1  想定外のエラー
//   2  FBX の入力パスが指定されていない / 拡張子が .fbx ではない
//   3  FBX ファイルが存在しない
//   4  FBX のインポートに失敗した
//   5  FBX にメッシュが存在しない
//   6  シーンの保存に失敗した
//   7  保存したシーンの再読み込み・参照の検証に失敗した
//   （198 は Unity のライセンス無効時の終了コードのため使用しない）
//
// 繰り返し実行について:
//   - シーンは毎回空のシーンから作り直して上書き保存するため、モデル・カメラ・ライトは重複しない。
//   - FBX は Assets/Models/sample_house.fbx に上書きコピーする。既存の .meta は残るため GUID はそのまま維持される
//     （コピー前後の GUID をログに出力し、変わった場合は警告する）。
//   - FBX・シーンとその .meta は Git 管理しない生成資産。.meta が失われて GUID が変わっても、
//     シーンは毎回その時点の FBX を参照して作り直されるため、参照切れは発生しない。
//   - インポート設定は .meta ではなく SampleHouseModelPostprocessor で毎回適用するため、.meta を失っても設定は変わらない。

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using UnityEditor;
using UnityEditor.SceneManagement;
using UnityEngine;
using UnityEngine.SceneManagement;

public static class SampleHouseBuilder
{
    public const string FbxArgName = "-sampleHouseFbx";
    public const string FbxEnvName = "SAMPLE_HOUSE_FBX";

    public const string ModelsFolder = "Assets/Models";
    public const string ScenesFolder = "Assets/Scenes";
    public const string ModelAssetPath = ModelsFolder + "/sample_house.fbx";
    public const string ScenePath = ScenesFolder + "/SampleHouse.unity";

    const string ModelRootName = "SampleHouse";
    const string CameraName = "Main Camera";
    const string LightName = "Directional Light";
    const string LogPrefix = "[SampleHouseBuilder] ";

    // カメラの画角（縦）と、フレーミング計算に使う想定アスペクト比（WebGL の標準的な横長画面）。
    const float CameraFieldOfView = 40f;
    const float AssumedAspect = 16f / 9f;
    const float FramingMargin = 1.1f;

    const int ExitUnexpected = 1;
    const int ExitInvalidArgument = 2;
    const int ExitFileNotFound = 3;
    const int ExitImportFailed = 4;
    const int ExitNoMesh = 5;
    const int ExitSaveFailed = 6;
    const int ExitBrokenReference = 7;

    sealed class BuildException : Exception
    {
        public readonly int ExitCode;

        public BuildException(int exitCode, string message) : base(message)
        {
            ExitCode = exitCode;
        }
    }

    sealed class ModelSummary
    {
        public string Guid;
        public int MeshCount;
        public List<string> MeshNames = new List<string>();
        public int MaterialCount;
    }

    /// <summary>
    /// -executeMethod SampleHouseBuilder.Run から呼び出すエントリポイント。
    /// バッチモードでは処理結果に応じた終了コードで Editor を終了する。
    /// </summary>
    public static void Run()
    {
        int exitCode = 0;

        if (Application.isBatchMode)
        {
            // ログを読みやすくするため、通常ログのスタックトレースを省略する（エラーは残す）。
            Application.SetStackTraceLogType(LogType.Log, StackTraceLogType.None);
            Application.SetStackTraceLogType(LogType.Warning, StackTraceLogType.None);
        }

        try
        {
            Log("開始");
            string sourcePath = ResolveSourcePath();
            Build(sourcePath);
            Log("成功: " + ScenePath + " を生成しました");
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

    static void Build(string sourcePath)
    {
        // 1. FBX を Assets/Models/ に配置してインポート
        GameObject modelAsset = CopyAndImport(sourcePath);

        // 2. メッシュ・マテリアル情報をログ出力
        ModelSummary assetSummary = InspectModelAsset(modelAsset);

        // 3. 新規シーンを作成し、モデル・カメラ・ライトを配置
        Scene scene = EditorSceneManager.NewScene(NewSceneSetup.EmptyScene, NewSceneMode.Single);
        GameObject model = PlaceModel(modelAsset, scene);
        Bounds bounds = CalculateBounds(model);
        LogBounds("シーン配置後のワールド Bounds", bounds);
        CreateCamera(scene, model, bounds);
        CreateLight(scene);

        // 4. シーンを保存
        SaveScene(scene);

        // 5. 保存したシーンを再読み込みして検証
        VerifySavedScene(assetSummary);
    }

    // ------------------------------------------------------------------
    // 入力
    // ------------------------------------------------------------------

    static string ResolveSourcePath()
    {
        string path = GetCommandLineValue(FbxArgName);
        string source = "コマンドライン引数 " + FbxArgName;

        if (string.IsNullOrEmpty(path))
        {
            path = Environment.GetEnvironmentVariable(FbxEnvName);
            source = "環境変数 " + FbxEnvName;
        }

        if (string.IsNullOrEmpty(path))
        {
            throw new BuildException(ExitInvalidArgument,
                "FBX の入力パスが指定されていません。" + FbxArgName + " <path> または環境変数 " + FbxEnvName + " で指定してください。");
        }

        // 相対パスは Unity Editor プロセスのカレントディレクトリを基準に解決される。絶対パスでの指定を推奨する。
        string fullPath = Path.GetFullPath(path);
        Log("FBX 入力パス（" + source + "）: " + fullPath);

        if (!string.Equals(Path.GetExtension(fullPath), ".fbx", StringComparison.OrdinalIgnoreCase))
        {
            throw new BuildException(ExitInvalidArgument, "入力ファイルの拡張子が .fbx ではありません: " + fullPath);
        }

        if (!File.Exists(fullPath))
        {
            throw new BuildException(ExitFileNotFound, "FBX ファイルが存在しません: " + fullPath);
        }

        long size = new FileInfo(fullPath).Length;
        if (size == 0)
        {
            throw new BuildException(ExitImportFailed, "FBX ファイルのサイズが 0 バイトです: " + fullPath);
        }

        Log("FBX ファイルサイズ: " + size + " bytes");
        return fullPath;
    }

    static string GetCommandLineValue(string name)
    {
        string[] args = Environment.GetCommandLineArgs();
        for (int i = 0; i < args.Length - 1; i++)
        {
            if (string.Equals(args[i], name, StringComparison.Ordinal))
            {
                return args[i + 1];
            }
        }
        return null;
    }

    // ------------------------------------------------------------------
    // FBX の配置・インポート
    // ------------------------------------------------------------------

    static GameObject CopyAndImport(string sourcePath)
    {
        EnsureFolder(ModelsFolder);

        // 既存の FBX があれば、上書き前の GUID を記録する（再実行時に GUID が維持されるかの確認用）
        string previousGuid = File.Exists(ToFullPath(ModelAssetPath)) ? AssetDatabase.AssetPathToGUID(ModelAssetPath) : "";

        string destFullPath = ToFullPath(ModelAssetPath);
        if (string.Equals(sourcePath, destFullPath, StringComparison.Ordinal))
        {
            Log("入力ファイルが配置先と同じため、コピーを省略します: " + ModelAssetPath);
        }
        else
        {
            File.Copy(sourcePath, destFullPath, true);
            Log("FBX を配置しました: " + ModelAssetPath);
        }

        AssetDatabase.ImportAsset(ModelAssetPath,
            ImportAssetOptions.ForceUpdate | ImportAssetOptions.ForceSynchronousImport);

        var importer = AssetImporter.GetAtPath(ModelAssetPath) as ModelImporter;
        if (importer == null)
        {
            throw new BuildException(ExitImportFailed,
                "FBX のインポートに失敗しました（ModelImporter を取得できません）: " + ModelAssetPath);
        }

        var modelAsset = AssetDatabase.LoadAssetAtPath<GameObject>(ModelAssetPath);
        if (modelAsset == null)
        {
            throw new BuildException(ExitImportFailed,
                "FBX のインポートに失敗しました（モデルを読み込めません）: " + ModelAssetPath);
        }

        string guid = AssetDatabase.AssetPathToGUID(ModelAssetPath);
        Log("FBX をインポートしました: " + ModelAssetPath + "（GUID " + guid + "）");
        if (string.IsNullOrEmpty(previousGuid))
        {
            Log("FBX の GUID: 新規に割り当てられました（初回実行、または .meta が存在しなかった）");
        }
        else if (previousGuid == guid)
        {
            Log("FBX の GUID: 前回から維持されています");
        }
        else
        {
            LogWarning("FBX の GUID が変わりました（前回 " + previousGuid + " → 今回 " + guid + "）。シーンは今回の GUID で作り直します。");
        }
        return modelAsset;
    }

    static ModelSummary InspectModelAsset(GameObject modelAsset)
    {
        var summary = new ModelSummary();
        summary.Guid = AssetDatabase.AssetPathToGUID(ModelAssetPath);

        Mesh[] meshes = AssetDatabase.LoadAllAssetsAtPath(ModelAssetPath).OfType<Mesh>().ToArray();
        if (meshes.Length == 0)
        {
            throw new BuildException(ExitNoMesh, "FBX にメッシュが存在しません: " + ModelAssetPath);
        }

        summary.MeshCount = meshes.Length;
        Log("メッシュ数: " + meshes.Length);
        foreach (Mesh mesh in meshes.OrderBy(m => m.name, StringComparer.Ordinal))
        {
            summary.MeshNames.Add(mesh.name);
            long indexCount = 0;
            for (int i = 0; i < mesh.subMeshCount; i++)
            {
                indexCount += mesh.GetIndexCount(i);
            }
            Log(string.Format("  メッシュ: {0}（頂点 {1}、三角形 {2}、サブメッシュ {3}、Bounds center {4} size {5}）",
                mesh.name, mesh.vertexCount, indexCount / 3, mesh.subMeshCount,
                FormatVector(mesh.bounds.center), FormatVector(mesh.bounds.size)));
        }

        Renderer[] renderers = modelAsset.GetComponentsInChildren<Renderer>(true);
        Material[] materials = renderers
            .SelectMany(r => r.sharedMaterials)
            .Where(m => m != null)
            .Distinct()
            .OrderBy(m => m.name, StringComparer.Ordinal)
            .ToArray();

        summary.MaterialCount = materials.Length;
        Log("マテリアル数: " + materials.Length);
        foreach (Material material in materials)
        {
            string color = material.HasProperty("_Color") ? FormatColor(material.color) : "（_Color なし）";
            string shader = material.shader != null ? material.shader.name : "（なし）";
            Log("  マテリアル: " + material.name + "（シェーダー " + shader + "、色 " + color + "）");
        }

        int nullMaterialSlots = renderers.Sum(r => r.sharedMaterials.Count(m => m == null));
        if (nullMaterialSlots > 0)
        {
            LogWarning("マテリアルが割り当てられていないスロットがあります: " + nullMaterialSlots + " 個");
        }

        return summary;
    }

    // ------------------------------------------------------------------
    // シーン構築
    // ------------------------------------------------------------------

    static GameObject PlaceModel(GameObject modelAsset, Scene scene)
    {
        var model = PrefabUtility.InstantiatePrefab(modelAsset, scene) as GameObject;
        if (model == null)
        {
            throw new BuildException(ExitImportFailed, "モデルをシーンに配置できませんでした: " + ModelAssetPath);
        }

        model.name = ModelRootName;
        model.transform.SetPositionAndRotation(Vector3.zero, Quaternion.identity);
        model.transform.localScale = Vector3.one;
        Log("モデルを配置しました: " + ModelRootName);
        return model;
    }

    static Bounds CalculateBounds(GameObject root)
    {
        Renderer[] renderers = root.GetComponentsInChildren<Renderer>(true);
        if (renderers.Length == 0)
        {
            throw new BuildException(ExitNoMesh, "配置したモデルに Renderer が存在しません: " + root.name);
        }

        Bounds bounds = renderers[0].bounds;
        for (int i = 1; i < renderers.Length; i++)
        {
            bounds.Encapsulate(renderers[i].bounds);
        }
        return bounds;
    }

    static void CreateCamera(Scene scene, GameObject model, Bounds bounds)
    {
        var cameraObject = new GameObject(CameraName);
        SceneManager.MoveGameObjectToScene(cameraObject, scene);
        cameraObject.tag = "MainCamera";

        var camera = cameraObject.AddComponent<Camera>();
        camera.fieldOfView = CameraFieldOfView;
        camera.clearFlags = CameraClearFlags.Skybox;

        // 入口（名前に "Door" を含むメッシュ）が見える側の斜め上から見下ろす。見つからなければ -Z 側から見る。
        Vector3 horizontal = new Vector3(0f, 0f, -1f);
        Renderer door = model.GetComponentsInChildren<Renderer>(true)
            .FirstOrDefault(r => r.name.IndexOf("Door", StringComparison.OrdinalIgnoreCase) >= 0);
        if (door != null)
        {
            Vector3 offset = door.bounds.center - bounds.center;
            offset.y = 0f;
            if (offset.sqrMagnitude > 1e-6f)
            {
                horizontal = offset.normalized;
            }
        }
        // 正面から右に 35° 回り込み、上から 25° 見下ろす方向。
        horizontal = Quaternion.AngleAxis(-35f, Vector3.up) * horizontal;
        Vector3 direction = (horizontal * Mathf.Cos(25f * Mathf.Deg2Rad) + Vector3.up * Mathf.Sin(25f * Mathf.Deg2Rad)).normalized;

        // Bounds を包む球が縦・横の画角に収まる距離を求める。
        float radius = Mathf.Max(bounds.extents.magnitude, 0.01f);
        float verticalHalf = CameraFieldOfView * 0.5f * Mathf.Deg2Rad;
        float horizontalHalf = Mathf.Atan(Mathf.Tan(verticalHalf) * AssumedAspect);
        float halfFov = Mathf.Min(verticalHalf, horizontalHalf);
        float distance = radius / Mathf.Sin(halfFov) * FramingMargin;

        cameraObject.transform.position = bounds.center + direction * distance;
        cameraObject.transform.LookAt(bounds.center);
        camera.nearClipPlane = Mathf.Max(0.01f, (distance - radius) * 0.5f);
        camera.farClipPlane = distance + radius * 2f;

        Log(string.Format("カメラを配置しました: 位置 {0}、注視点 {1}、距離 {2:F2}、near {3:F2}、far {4:F2}",
            FormatVector(cameraObject.transform.position), FormatVector(bounds.center), distance,
            camera.nearClipPlane, camera.farClipPlane));
    }

    static void CreateLight(Scene scene)
    {
        var lightObject = new GameObject(LightName);
        SceneManager.MoveGameObjectToScene(lightObject, scene);
        lightObject.transform.rotation = Quaternion.Euler(50f, -30f, 0f);

        var light = lightObject.AddComponent<Light>();
        light.type = LightType.Directional;
        light.intensity = 1.0f;
        light.color = Color.white;
        light.shadows = LightShadows.Soft;
        RenderSettings.sun = light;

        Log("Directional Light を配置しました: 回転 " + FormatVector(lightObject.transform.eulerAngles));
    }

    static void SaveScene(Scene scene)
    {
        EnsureFolder(ScenesFolder);

        bool saved;
        try
        {
            saved = EditorSceneManager.SaveScene(scene, ScenePath);
        }
        catch (Exception e)
        {
            throw new BuildException(ExitSaveFailed, "シーンの保存に失敗しました: " + ScenePath + ": " + e.Message);
        }

        if (!saved || !File.Exists(ToFullPath(ScenePath)))
        {
            throw new BuildException(ExitSaveFailed, "シーンの保存に失敗しました: " + ScenePath);
        }

        AssetDatabase.SaveAssets();
        AssetDatabase.ImportAsset(ScenePath, ImportAssetOptions.ForceSynchronousImport);
        Log("シーンを保存しました: " + ScenePath);
    }

    // ------------------------------------------------------------------
    // 保存したシーンの検証
    // ------------------------------------------------------------------

    static void VerifySavedScene(ModelSummary expected)
    {
        Scene scene;
        try
        {
            scene = EditorSceneManager.OpenScene(ScenePath, OpenSceneMode.Single);
        }
        catch (Exception e)
        {
            throw new BuildException(ExitBrokenReference, "保存したシーンを再読み込みできません: " + ScenePath + ": " + e.Message);
        }

        if (!scene.IsValid() || !scene.isLoaded)
        {
            throw new BuildException(ExitBrokenReference, "保存したシーンを再読み込みできません: " + ScenePath);
        }

        var problems = new List<string>();
        GameObject[] roots = scene.GetRootGameObjects();

        // ルートオブジェクトがモデル・カメラ・ライトの 3 つだけで、重複がないこと
        var expectedRoots = new[] { ModelRootName, CameraName, LightName };
        foreach (string name in expectedRoots)
        {
            int count = roots.Count(r => r.name == name);
            if (count != 1)
            {
                problems.Add("ルートオブジェクト '" + name + "' の数が " + count + " です（期待値 1）");
            }
        }
        foreach (GameObject root in roots.Where(r => !expectedRoots.Contains(r.name)))
        {
            problems.Add("想定外のルートオブジェクトがあります: " + root.name);
        }

        // モデル（FBX の Prefab インスタンス）の参照を Unity の標準 API で検証する
        GameObject model = roots.FirstOrDefault(r => r.name == ModelRootName);
        if (model != null)
        {
            problems.AddRange(VerifyModel(model, expected));
        }

        GameObject cameraObject = roots.FirstOrDefault(r => r.name == CameraName);
        if (cameraObject != null && cameraObject.GetComponent<Camera>() == null)
        {
            problems.Add("'" + CameraName + "' に Camera コンポーネントがありません");
        }

        GameObject lightObject = roots.FirstOrDefault(r => r.name == LightName);
        Light light = lightObject != null ? lightObject.GetComponent<Light>() : null;
        if (lightObject != null && (light == null || light.type != LightType.Directional))
        {
            problems.Add("'" + LightName + "' に Directional Light がありません");
        }

        // スクリプトが失われたコンポーネントがないこと
        foreach (GameObject root in roots)
        {
            foreach (Transform t in root.GetComponentsInChildren<Transform>(true))
            {
                int missingScripts = GameObjectUtility.GetMonoBehavioursWithMissingScriptCount(t.gameObject);
                if (missingScripts > 0)
                {
                    problems.Add("スクリプトが見つからないコンポーネントがあります: " + t.name + "（" + missingScripts + " 個）");
                }
            }
        }

        // シーンが依存するアセットに FBX が含まれていること（AssetDatabase の依存関係で確認）
        string[] directDependencies = AssetDatabase.GetDependencies(ScenePath, false);
        if (!directDependencies.Contains(ModelAssetPath))
        {
            problems.Add("シーンの依存アセットに " + ModelAssetPath + " が含まれていません（依存: "
                + string.Join(", ", directDependencies.Where(d => d != ScenePath)) + "）");
        }

        if (problems.Count > 0)
        {
            foreach (string problem in problems)
            {
                LogError("  " + problem);
            }
            throw new BuildException(ExitBrokenReference,
                "保存したシーンの検証に失敗しました（" + problems.Count + " 件）: " + ScenePath);
        }

        Log("シーンの依存アセット: " + string.Join(", ", directDependencies.Where(d => d != ScenePath)));
        Log("再読み込み検証 OK: ルートオブジェクト " + roots.Length + " 個、メッシュ " + expected.MeshCount
            + " 個、マテリアル " + expected.MaterialCount + " 種類、参照切れなし");
    }

    /// <summary>
    /// 再読み込みしたシーン上のモデルについて、FBX への参照とメッシュ・マテリアルの参照を検証する。
    /// シーンファイルの YAML は解析せず、Prefab・MeshFilter・Renderer・Material の標準 API で判定する
    /// （組み込みアセットやパッケージへの参照を誤って参照切れと判定しないため）。
    /// </summary>
    static List<string> VerifyModel(GameObject model, ModelSummary expected)
    {
        var problems = new List<string>();

        // Prefab 参照: FBX の Prefab インスタンスとして接続され、参照先が Assets/Models/sample_house.fbx であること
        PrefabInstanceStatus status = PrefabUtility.GetPrefabInstanceStatus(model);
        if (status != PrefabInstanceStatus.Connected)
        {
            problems.Add("モデルが FBX の Prefab インスタンスとして接続されていません（状態 " + status + "）");
        }
        if (PrefabUtility.IsPrefabAssetMissing(model))
        {
            problems.Add("モデルの参照先の FBX が見つかりません（Missing Prefab）");
        }

        string sourcePath = PrefabUtility.GetPrefabAssetPathOfNearestInstanceRoot(model);
        if (sourcePath != ModelAssetPath)
        {
            problems.Add("モデルの参照先が想定と異なります（参照先 '" + sourcePath + "'、期待値 '" + ModelAssetPath + "'）");
        }

        // FBX の GUID がインポート時から変わっていないこと
        string currentGuid = AssetDatabase.AssetPathToGUID(ModelAssetPath);
        if (currentGuid != expected.Guid)
        {
            problems.Add("FBX の GUID がインポート時と異なります（インポート時 " + expected.Guid + "、現在 " + currentGuid + "）");
        }

        // MeshFilter: すべてメッシュを持ち、そのメッシュが FBX 内のアセットであること
        MeshFilter[] filters = model.GetComponentsInChildren<MeshFilter>(true);
        foreach (MeshFilter filter in filters)
        {
            if (filter.sharedMesh == null)
            {
                problems.Add("メッシュの参照が切れています: " + filter.name);
            }
            else if (AssetDatabase.GetAssetPath(filter.sharedMesh) != ModelAssetPath)
            {
                problems.Add("メッシュが FBX 以外を参照しています: " + filter.name + " → '"
                    + AssetDatabase.GetAssetPath(filter.sharedMesh) + "'");
            }
        }

        List<string> meshNames = filters.Select(f => f.sharedMesh).Where(m => m != null).Distinct()
            .Select(m => m.name).OrderBy(n => n, StringComparer.Ordinal).ToList();
        if (!meshNames.SequenceEqual(expected.MeshNames))
        {
            problems.Add("再読み込み後のメッシュが一致しません（再読み込み後 " + meshNames.Count + " 個 [" + string.Join(", ", meshNames)
                + "]、インポート時 " + expected.MeshCount + " 個 [" + string.Join(", ", expected.MeshNames) + "]）");
        }

        // Renderer / Material: 空きスロットがなく、シェーダーが有効であること
        Renderer[] renderers = model.GetComponentsInChildren<Renderer>(true);
        foreach (Renderer renderer in renderers)
        {
            Material[] materials = renderer.sharedMaterials;
            for (int i = 0; i < materials.Length; i++)
            {
                Material material = materials[i];
                if (material == null)
                {
                    problems.Add("マテリアルの参照が切れています: " + renderer.name + " のスロット " + i);
                }
                else if (material.shader == null || material.shader.name == "Hidden/InternalErrorShader")
                {
                    problems.Add("マテリアルのシェーダーが無効です: " + material.name + "（" + renderer.name + "）");
                }
            }
        }

        int materialCount = renderers.SelectMany(r => r.sharedMaterials).Where(m => m != null).Distinct().Count();
        if (materialCount != expected.MaterialCount)
        {
            problems.Add("再読み込み後のマテリアル数が " + materialCount + " です（インポート時 " + expected.MaterialCount + "）");
        }

        return problems;
    }

    // ------------------------------------------------------------------
    // ユーティリティ
    // ------------------------------------------------------------------

    /// <summary>"Assets/..." 形式のパスを、Unity プロジェクトのルートを基準とした絶対パスに変換する。</summary>
    static string ToFullPath(string assetPath)
    {
        string projectRoot = Directory.GetParent(Application.dataPath).FullName;
        return Path.GetFullPath(Path.Combine(projectRoot, assetPath));
    }

    static void EnsureFolder(string folder)
    {
        if (AssetDatabase.IsValidFolder(folder))
        {
            return;
        }

        string parent = Path.GetDirectoryName(folder).Replace('\\', '/');
        string name = Path.GetFileName(folder);
        EnsureFolder(parent);
        AssetDatabase.CreateFolder(parent, name);
        Log("フォルダを作成しました: " + folder);
    }

    static void LogBounds(string label, Bounds bounds)
    {
        Log(label + ": center " + FormatVector(bounds.center) + "、size " + FormatVector(bounds.size)
            + "、min " + FormatVector(bounds.min) + "、max " + FormatVector(bounds.max));
    }

    static string FormatVector(Vector3 v)
    {
        return string.Format(System.Globalization.CultureInfo.InvariantCulture, "({0:F3}, {1:F3}, {2:F3})", v.x, v.y, v.z);
    }

    static string FormatColor(Color c)
    {
        return string.Format(System.Globalization.CultureInfo.InvariantCulture, "RGBA({0:F3}, {1:F3}, {2:F3}, {3:F3})", c.r, c.g, c.b, c.a);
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

/// <summary>
/// Assets/Models/sample_house.fbx のインポート設定を毎回適用する。
/// .meta を Git 管理しないため、設定は .meta ではなくコードで管理する。
/// </summary>
public class SampleHouseModelPostprocessor : AssetPostprocessor
{
    void OnPreprocessModel()
    {
        if (!string.Equals(assetPath, SampleHouseBuilder.ModelAssetPath, StringComparison.Ordinal))
        {
            return;
        }

        var importer = (ModelImporter)assetImporter;

        // スケール: Blender 側で 1 unit = 1 m、FBX Units Scale で出力しているため、ファイルの単位をそのまま使う
        importer.globalScale = 1f;
        importer.useFileScale = true;

        // 座標系: Blender 側で Y-up / -Z forward・Apply Transform 済みのため、Unity 側では追加変換しない
        importer.bakeAxisConversion = false;

        // メッシュとマテリアルのみ取り込む（カメラ・ライト・アニメーション・コライダーは不要）
        importer.importCameras = false;
        importer.importLights = false;
        importer.importVisibility = false;
        importer.importBlendShapes = false;
        importer.importAnimation = false;
        importer.animationType = ModelImporterAnimationType.None;
        importer.addCollider = false;
        importer.isReadable = false;

        // マテリアル: Unity の既定値（Material Description によるインポート、FBX 内に埋め込み）を明示する。
        // テスト用プロジェクトでの色の一致確認と同じ条件にするため、既定値から変えない。
        // （Assets/Models/Materials などの外部マテリアルは生成しない）
        importer.materialImportMode = ModelImporterMaterialImportMode.ImportViaMaterialDescription;
        importer.materialLocation = ModelImporterMaterialLocation.InPrefab;
    }
}
