"""Blender 動作確認用サンプル: ローポリの家を生成して .blend / .fbx / .png を出力する。

Blender 内蔵 Python（bpy）で実行する。外部の 3D モデル・テクスチャ・追加 Python パッケージには依存しない。

実行例:
    blender --background --factory-startup --python-exit-code 1 \
        --python blender/scripts/create_sample_house.py -- \
        --output-dir /home/hatch/workspace/output/cc-muse/blender/sample-house

出力ファイル（出力先ディレクトリ直下）:
    sample_house.blend  シーン一式（家・地面・カメラ・ライト）
    sample_house.fbx    Unity 取り込み用。家と地面のメッシュのみ（カメラ・ライトは含めない）
    sample_house.png    Cycles CPU でのレンダリング画像（256x256）

座標系・単位:
    Blender は Z-up / 1 BU = 1 m で作成する。FBX は Unity 向けに Y-up・-Z forward・
    "FBX Units Scale" で書き出すため、Unity では回転 (0,0,0)・スケール (1,1,1)・1 unit = 1 m で取り込める。
"""

import argparse
import math
import os
import sys
import traceback

import bpy  # noqa: I001 - bpy を先に import する（bpy モジュール版では bmesh 等が bpy 経由で読み込まれるため）
import bmesh
from mathutils import Vector

DEFAULT_OUTPUT_DIR = "/home/hatch/workspace/output/cc-muse/blender/sample-house"
BASE_NAME = "sample_house"

# Muse のメモリ制約（available 389〜806 MiB の実績）を考慮したレンダリング設定
RENDER_RESOLUTION = 256
RENDER_SAMPLES = 4
RENDER_THREADS = 2

# 家の寸法（メートル）
BODY_WIDTH = 4.0   # X
BODY_DEPTH = 3.0   # Y
BODY_HEIGHT = 2.5  # Z
ROOF_HEIGHT = 1.4
ROOF_OVERHANG = 0.25
GROUND_SIZE = 12.0


def log(message):
    print(f"[create_sample_house] {message}", flush=True)


def parse_args():
    # Blender の引数と区別するため、"--" 以降をスクリプトの引数として扱う
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    parser = argparse.ArgumentParser(
        prog="create_sample_house.py",
        description="ローポリの家を生成し、.blend / .fbx / .png を出力します。",
    )
    parser.add_argument(
        "--output-dir",
        default=DEFAULT_OUTPUT_DIR,
        help=f"出力先ディレクトリ（デフォルト: {DEFAULT_OUTPUT_DIR}）",
    )
    return parser.parse_args(argv)


# ---------------------------------------------------------------------------
# シーン初期化
# ---------------------------------------------------------------------------

def reset_scene():
    """既定のキューブ・カメラ・ライトなどを含まない空のシーンにする。"""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.name = "SampleHouse"
    # 単位はメートル（1 BU = 1 m）。Unity の 1 unit = 1 m に合わせる
    scene.unit_settings.system = "METRIC"
    scene.unit_settings.scale_length = 1.0
    scene.unit_settings.length_unit = "METERS"
    return scene


# ---------------------------------------------------------------------------
# マテリアル
# ---------------------------------------------------------------------------

def make_material(name, rgb, roughness=0.6):
    mat = bpy.data.materials.new(name)
    color = (*rgb, 1.0)
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes.get("Principled BSDF")
    bsdf.inputs["Base Color"].default_value = color
    bsdf.inputs["Roughness"].default_value = roughness
    # ビューポート表示色（FBX の Diffuse Color としても書き出される）
    mat.diffuse_color = color
    mat.roughness = roughness
    return mat


def create_materials():
    return {
        "wall": make_material("M_Wall", (0.85, 0.75, 0.55)),
        "roof": make_material("M_Roof", (0.60, 0.12, 0.10)),
        "door": make_material("M_Door", (0.35, 0.20, 0.10)),
        "window": make_material("M_Window", (0.45, 0.70, 0.90), roughness=0.15),
        "ground": make_material("M_Ground", (0.25, 0.50, 0.20), roughness=0.9),
    }


# ---------------------------------------------------------------------------
# メッシュ生成
# ---------------------------------------------------------------------------

def create_mesh_object(name, verts, faces, material, location=(0.0, 0.0, 0.0)):
    """頂点・面からメッシュオブジェクトを作成し、シーンに追加する。"""
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(verts, [], faces)

    # 法線を外向きに揃える（Unity 側での裏面表示を防ぐ）
    bm = bmesh.new()
    bm.from_mesh(mesh)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    bm.to_mesh(mesh)
    bm.free()

    mesh.validate()
    mesh.update()
    mesh.materials.append(material)
    for poly in mesh.polygons:
        poly.use_smooth = False  # ローポリらしいフラットシェーディング

    obj = bpy.data.objects.new(name, mesh)
    obj.location = location
    bpy.context.scene.collection.objects.link(obj)
    return obj


def box(name, size, location, material):
    """原点が底面中心の直方体。size = (X, Y, Z)。"""
    sx, sy, sz = size[0] / 2.0, size[1] / 2.0, size[2]
    verts = [
        (-sx, -sy, 0.0), (sx, -sy, 0.0), (sx, sy, 0.0), (-sx, sy, 0.0),
        (-sx, -sy, sz), (sx, -sy, sz), (sx, sy, sz), (-sx, sy, sz),
    ]
    faces = [
        (0, 3, 2, 1),  # 底面
        (4, 5, 6, 7),  # 上面
        (0, 1, 5, 4),  # 前面 (-Y)
        (1, 2, 6, 5),  # 右面 (+X)
        (2, 3, 7, 6),  # 背面 (+Y)
        (3, 0, 4, 7),  # 左面 (-X)
    ]
    return create_mesh_object(name, verts, faces, material, location)


def gable_roof(name, width, depth, height, location, material):
    """棟が X 軸方向の三角屋根（三角柱）。原点は底面中心。"""
    sx, sy = width / 2.0, depth / 2.0
    verts = [
        (-sx, -sy, 0.0), (-sx, sy, 0.0), (-sx, 0.0, height),  # 左妻側
        (sx, -sy, 0.0), (sx, sy, 0.0), (sx, 0.0, height),     # 右妻側
    ]
    faces = [
        (0, 2, 1),     # 左の三角形
        (3, 4, 5),     # 右の三角形
        (0, 3, 5, 2),  # 前側の屋根面 (-Y)
        (1, 2, 5, 4),  # 後側の屋根面 (+Y)
        (0, 1, 4, 3),  # 底面
    ]
    return create_mesh_object(name, verts, faces, material, location)


def plane(name, size, location, material):
    s = size / 2.0
    verts = [(-s, -s, 0.0), (s, -s, 0.0), (s, s, 0.0), (-s, s, 0.0)]
    obj = create_mesh_object(name, verts, [(0, 1, 2, 3)], material, location)
    # 地面は単一面なので recalc が下向きにする可能性がある。上向き（+Z）を保証する
    if obj.data.polygons[0].normal.z < 0:
        obj.data.flip_normals()
        obj.data.update()
    return obj


def create_house(mats):
    """家と地面のメッシュオブジェクトを作成して返す（FBX 書き出し対象）。"""
    front_y = -BODY_DEPTH / 2.0
    side_x = BODY_WIDTH / 2.0
    inset = 0.04       # 壁から少し手前に出す（Z ファイティング防止）
    thickness = 0.08

    objects = [
        plane("Ground", GROUND_SIZE, (0.0, 0.0, 0.0), mats["ground"]),
        box("House_Body", (BODY_WIDTH, BODY_DEPTH, BODY_HEIGHT), (0.0, 0.0, 0.0), mats["wall"]),
        gable_roof(
            "House_Roof",
            BODY_WIDTH + ROOF_OVERHANG * 2,
            BODY_DEPTH + ROOF_OVERHANG * 2,
            ROOF_HEIGHT,
            (0.0, 0.0, BODY_HEIGHT),
            mats["roof"],
        ),
        box("House_Door", (0.9, thickness, 1.8), (0.0, front_y - inset, 0.0), mats["door"]),
        box("House_Window_FrontLeft", (0.8, thickness, 0.8),
            (-1.3, front_y - inset, 1.1), mats["window"]),
        box("House_Window_FrontRight", (0.8, thickness, 0.8),
            (1.3, front_y - inset, 1.1), mats["window"]),
        box("House_Window_Right", (thickness, 0.8, 0.8),
            (side_x + inset, 0.0, 1.1), mats["window"]),
    ]
    return objects


# ---------------------------------------------------------------------------
# カメラ・ライト・ワールド（レンダリング用。FBX には含めない）
# ---------------------------------------------------------------------------

def look_at(obj, target):
    direction = Vector(target) - obj.location
    obj.rotation_euler = direction.to_track_quat("-Z", "Y").to_euler()


def create_camera(scene):
    cam_data = bpy.data.cameras.new("RenderCamera")
    cam_data.lens = 35.0
    cam = bpy.data.objects.new("RenderCamera", cam_data)
    scene.collection.objects.link(cam)
    cam.location = (7.5, -9.0, 5.5)
    look_at(cam, (0.0, 0.0, 1.6))
    scene.camera = cam
    return cam


def create_light(scene):
    light_data = bpy.data.lights.new("SunLight", type="SUN")
    light_data.energy = 3.0
    light_data.angle = math.radians(5.0)
    light = bpy.data.objects.new("SunLight", light_data)
    scene.collection.objects.link(light)
    light.location = (4.0, -6.0, 8.0)
    light.rotation_euler = (math.radians(45.0), math.radians(10.0), math.radians(30.0))
    return light


def create_world(scene):
    world = bpy.data.worlds.new("SampleWorld")
    world.use_nodes = True
    background = world.node_tree.nodes.get("Background")
    background.inputs["Color"].default_value = (0.60, 0.75, 0.95, 1.0)
    background.inputs["Strength"].default_value = 0.6
    scene.world = world


# ---------------------------------------------------------------------------
# レンダリング設定
# ---------------------------------------------------------------------------

def configure_render(scene, png_path):
    render = scene.render
    render.engine = "CYCLES"
    render.resolution_x = RENDER_RESOLUTION
    render.resolution_y = RENDER_RESOLUTION
    render.resolution_percentage = 100
    render.threads_mode = "FIXED"
    render.threads = RENDER_THREADS
    render.use_persistent_data = False
    render.image_settings.file_format = "PNG"
    render.image_settings.color_mode = "RGB"
    render.image_settings.color_depth = "8"
    render.filepath = png_path

    cycles = scene.cycles
    cycles.device = "CPU"  # GPU / Vulkan は使用しない
    cycles.samples = RENDER_SAMPLES
    cycles.use_adaptive_sampling = False
    cycles.use_denoising = False
    cycles.use_preview_denoising = False
    cycles.preview_samples = RENDER_SAMPLES
    cycles.tile_size = RENDER_RESOLUTION

    # マテリアル色をそのまま確認しやすいよう Standard ビュー変換を使う
    scene.view_settings.view_transform = "Standard"
    scene.view_settings.look = "None"


# ---------------------------------------------------------------------------
# 出力
# ---------------------------------------------------------------------------

def ensure_output(path):
    if not os.path.isfile(path) or os.path.getsize(path) == 0:
        raise RuntimeError(f"出力ファイルが生成されていません: {path}")
    log(f"出力: {path} ({os.path.getsize(path)} bytes)")


def save_blend(path):
    bpy.ops.wm.save_as_mainfile(filepath=path, check_existing=False, compress=False)
    ensure_output(path)


def export_fbx(path, mesh_objects):
    """家と地面のメッシュのみを Unity 向けの座標軸・スケールで書き出す。"""
    bpy.ops.object.select_all(action="DESELECT")
    for obj in mesh_objects:
        obj.select_set(True)
    bpy.context.view_layer.objects.active = mesh_objects[0]

    result = bpy.ops.export_scene.fbx(
        filepath=path,
        check_existing=False,
        use_selection=True,
        object_types={"MESH"},            # カメラ・ライトは含めない
        # Unity 向け: Y-up / -Z forward、単位スケールを FBX に反映
        axis_forward="-Z",
        axis_up="Y",
        global_scale=1.0,
        apply_unit_scale=True,
        apply_scale_options="FBX_SCALE_UNITS",
        # 軸変換をメッシュに焼き込み、Unity でのルート回転 (-90, 0, 0) を防ぐ
        bake_space_transform=True,
        use_mesh_modifiers=True,
        mesh_smooth_type="FACE",
        use_tspace=False,
        add_leaf_bones=False,
        bake_anim=False,
        path_mode="AUTO",
        embed_textures=False,
    )
    if "FINISHED" not in result:
        raise RuntimeError(f"FBX 書き出しに失敗しました: {result}")
    ensure_output(path)


def render_png(scene, path):
    result = bpy.ops.render.render(write_still=True)
    if "FINISHED" not in result:
        raise RuntimeError(f"レンダリングに失敗しました: {result}")
    ensure_output(path)


def main():
    args = parse_args()
    output_dir = os.path.abspath(os.path.expanduser(args.output_dir))
    os.makedirs(output_dir, exist_ok=True)

    blend_path = os.path.join(output_dir, f"{BASE_NAME}.blend")
    fbx_path = os.path.join(output_dir, f"{BASE_NAME}.fbx")
    png_path = os.path.join(output_dir, f"{BASE_NAME}.png")

    log(f"Blender {bpy.app.version_string} / Python {sys.version.split()[0]}")
    log(f"出力先: {output_dir}")

    scene = reset_scene()
    mats = create_materials()
    mesh_objects = create_house(mats)
    create_camera(scene)
    create_light(scene)
    create_world(scene)
    configure_render(scene, png_path)

    # 変形を適用済みの状態（回転 0 / スケール 1）であることを明示
    for obj in mesh_objects:
        obj.rotation_euler = (0.0, 0.0, 0.0)
        obj.scale = (1.0, 1.0, 1.0)

    save_blend(blend_path)
    export_fbx(fbx_path, mesh_objects)
    log(
        f"レンダリング開始: Cycles CPU {RENDER_RESOLUTION}x{RENDER_RESOLUTION}, "
        f"samples={RENDER_SAMPLES}, threads={RENDER_THREADS}, denoise=off"
    )
    render_png(scene, png_path)
    log("完了")


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception:  # noqa: BLE001 - Blender に非ゼロ終了コードを返すため全例外を捕捉
        traceback.print_exc()
        log("エラーにより異常終了しました")
        sys.stdout.flush()
        sys.stderr.flush()
        sys.exit(1)
