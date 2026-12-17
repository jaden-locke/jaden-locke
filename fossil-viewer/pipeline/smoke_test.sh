#!/usr/bin/env bash
# Pipeline smoke test for the fossil viewer content package.
#   Blender (bpy) -> GLB + Y-up USDZ -> USD validators -> meshopt/WebP compression
#   -> three.js load in headless Chromium, checking that element node names survive.
# Usage: fossil-viewer/pipeline/smoke_test.sh [work_dir]
# Needs python3, node/npm/npx, and Playwright with Chromium (preinstalled in Claude Code cloud sessions).
set -euo pipefail

BPY_VERSION=5.3.1
USD_VERSION=26.11
GLTF_TRANSFORM_VERSION=4.5.1
THREE_VERSION=0.187.0
PORT=8765

WORK="${1:-$(mktemp -d)}"
mkdir -p "$WORK/scripts" "$WORK/out" "$WORK/pkg" "$WORK/site"
PY="$WORK/venv/bin/python"

if [ ! -x "$PY" ]; then
  python3 -m venv "$WORK/venv"
  "$WORK/venv/bin/pip" install -q "bpy==$BPY_VERSION" "usd-core==$USD_VERSION"
fi

cat > "$WORK/scripts/export.py" <<'EOF'
import bpy, bmesh, os, sys
out = sys.argv[1]
bpy.ops.wm.read_factory_settings(use_empty=True)

# A stand-in skeletal element with a material (Blender is Z-up; exporters convert to Y-up).
bpy.ops.mesh.primitive_uv_sphere_add(segments=32, ring_count=16, radius=0.1, location=(0, 0, 0.9))
bone = bpy.context.active_object
bone.name = "L_test_bone"
mat = bpy.data.materials.new("bone")
mat.use_nodes = True
mat.node_tree.nodes["Principled BSDF"].inputs["Base Color"].default_value = (0.85, 0.8, 0.7, 1)
bone.data.materials.append(mat)

# A script-built soft-tissue shell: centerline with radii -> Skin -> Subdivision -> voxel Remesh -> Decimate.
pts = [(0.0, 0, 1.0, 0.05), (0.2, 0, 0.98, 0.08), (0.45, 0, 0.92, 0.06), (0.7, 0, 0.95, 0.15),
       (1.0, 0, 0.93, 0.19), (1.3, 0, 0.9, 0.14), (1.7, 0, 0.88, 0.08), (2.2, 0, 0.85, 0.05), (2.8, 0, 0.82, 0.02)]
me = bpy.data.meshes.new("restoration_shell")
shell = bpy.data.objects.new("restoration_shell", me)
bpy.context.collection.objects.link(shell)
bm = bmesh.new()
vs = [bm.verts.new(p[:3]) for p in pts]
for a, b in zip(vs, vs[1:]):
    bm.edges.new((a, b))
bm.to_mesh(me)
bm.free()
bpy.ops.object.select_all(action='DESELECT')
bpy.context.view_layer.objects.active = shell
shell.select_set(True)
bpy.ops.object.modifier_add(type='SKIN')
for i, p in enumerate(pts):
    me.skin_vertices[0].data[i].radius = (p[3], p[3] * 0.8)
bpy.ops.object.modifier_add(type='SUBSURF'); shell.modifiers[-1].levels = 2
bpy.ops.object.modifier_add(type='REMESH'); shell.modifiers[-1].mode = 'VOXEL'; shell.modifiers[-1].voxel_size = 0.01
bpy.ops.object.modifier_add(type='DECIMATE'); shell.modifiers[-1].ratio = 0.25
for name in [m.name for m in shell.modifiers]:
    bpy.ops.object.modifier_apply(modifier=name)

bpy.ops.export_scene.gltf(filepath=os.path.join(out, "smoke.glb"), export_format='GLB')
bpy.ops.wm.usd_export(filepath=os.path.join(out, "smoke.usdz"), convert_orientation=True,
                      export_global_up_selection='Y', export_global_forward_selection='NEGATIVE_Z')
print(f"Blender {bpy.app.version_string}: shell {len(shell.data.polygons)} faces, "
      f"{tuple(round(d, 2) for d in shell.dimensions)} m")
EOF

cat > "$WORK/scripts/validate_usdz.py" <<'EOF'
import sys
from pxr import Usd, UsdGeom, UsdValidation
names = ["usdUtilsValidators:UsdzPackageValidator", "usdUtilsValidators:RootPackageValidator",
         "usdUtilsValidators:PackageEncapsulationValidator", "usdShadeValidators:ShaderSdrCompliance",
         "usdShadeValidators:MaterialBindingApiAppliedValidator"]
reg = UsdValidation.ValidationRegistry()
stage = Usd.Stage.Open(sys.argv[1])
errors = UsdValidation.ValidationContext([reg.GetOrLoadValidatorByName(n) for n in names]).Validate(stage)
up = UsdGeom.GetStageUpAxis(stage)
print(f"USD {'.'.join(map(str, Usd.GetVersion()))}: upAxis={up}, validation errors={len(errors)}")
for e in errors:
    print("  -", e.GetMessage())
sys.exit(1 if errors or up != "Y" else 0)
EOF

cat > "$WORK/site/index.html" <<'EOF'
<!DOCTYPE html><html><head><meta charset="utf-8"><title>smoke</title>
<script type="importmap">{"imports":{"three":"/pkg/node_modules/three/build/three.module.js","three/addons/":"/pkg/node_modules/three/examples/jsm/"}}</script>
</head><body style="margin:0"><script type="module">
import * as THREE from 'three';
import { GLTFLoader } from 'three/addons/loaders/GLTFLoader.js';
import { MeshoptDecoder } from 'three/addons/libs/meshopt_decoder.module.js';
const r = new THREE.WebGLRenderer(); r.setSize(480, 320); document.body.appendChild(r.domElement);
const s = new THREE.Scene(); s.add(new THREE.HemisphereLight(0xffffff, 0x444444, 3));
const c = new THREE.PerspectiveCamera(40, 1.5, 0.01, 100); c.position.set(1.4, 1.2, 3.2); c.lookAt(1.4, 0.9, 0);
const loader = new GLTFLoader().setMeshoptDecoder(MeshoptDecoder);
loader.loadAsync('/out/smoke_opt.glb').then(g => {
  s.add(g.scene); r.render(s, c);
  const names = []; g.scene.traverse(o => { if (o.isMesh) names.push(o.name || o.parent?.name); });
  window.__r = { ok: true, three: THREE.REVISION, webgl2: r.capabilities.isWebGL2, meshes: names };
}).catch(e => { window.__r = { ok: false, error: String(e) }; });
</script></body></html>
EOF

cat > "$WORK/scripts/viewer_check.js" <<'EOF'
const { chromium } = require('playwright');
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ deviceScaleFactor: 1 });
  const errors = [];
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
  await page.goto(process.argv[2]);
  await page.waitForFunction(() => window.__r, null, { timeout: 60000 });
  const r = await page.evaluate(() => window.__r);
  await page.screenshot({ path: process.argv[3] });
  await browser.close();
  console.log('three.js:', JSON.stringify(r), errors.length ? `console errors: ${errors}` : '');
  process.exit(r.ok && !errors.length && r.meshes.includes('L_test_bone') ? 0 : 1);
})().catch(e => { console.error(e.message); process.exit(1); });
EOF

echo "1/4 Blender export"
"$PY" -I "$WORK/scripts/export.py" "$WORK/out" 2>&1 | grep -E '^Blender|Error' || true

echo "2/4 USDZ validation"
"$PY" -I "$WORK/scripts/validate_usdz.py" "$WORK/out/smoke.usdz"

echo "3/4 GLB compression (keeps one node per element: no join/flatten/palette, no automatic simplification)"
(cd "$WORK/out" && npx -y "@gltf-transform/cli@$GLTF_TRANSFORM_VERSION" optimize smoke.glb smoke_opt.glb \
  --compress meshopt --texture-compress webp --join false --flatten false --palette false --simplify false 2>&1 | tail -1)

echo "4/4 three.js load in headless Chromium"
(cd "$WORK/pkg" && [ -d node_modules/three ] || (npm init -y >/dev/null && npm install -s "three@$THREE_VERSION"))
python3 -I -m http.server "$PORT" --directory "$WORK" >/dev/null 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null || true' EXIT
sleep 1
node "$WORK/scripts/viewer_check.js" "http://localhost:$PORT/site/index.html" "$WORK/out/smoke.png"
echo "Smoke test passed. Outputs in $WORK/out"
