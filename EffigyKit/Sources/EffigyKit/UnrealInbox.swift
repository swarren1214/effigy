import Foundation

/// Drops approved takes into the Unreal project, next to a Python script that imports them.
///
///   <Project>/Effigy/Inbox/<Session>/<Asset>.glb
///   <Project>/Effigy/import_effigy.py      (Tools → Execute Python Script… in Unreal)
///
/// The Inbox sits outside Content/ on purpose, so Unreal never auto-imports half-written files.
public enum UnrealInbox {
    public enum InboxError: LocalizedError {
        case noProject
        public var errorDescription: String? { "Choose your Unreal project in Settings first." }
    }

    /// The folder that holds the .uproject, from a path to the .uproject or its folder.
    public static func projectFolder(_ path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        if url.pathExtension == "uproject" { return url.deletingLastPathComponent() }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return url
    }

    @discardableResult
    public static func send(_ take: ProcessedTake, assetName: String, session: String, projectPath: String) throws -> URL {
        guard let project = projectFolder(projectPath) else { throw InboxError.noProject }
        let root = project.appendingPathComponent("Effigy", isDirectory: true)
        let folder = root.appendingPathComponent("Inbox", isDirectory: true)
            .appendingPathComponent(safeName(session), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tmp = folder.appendingPathComponent(".\(assetName).glb.partial")
        let out = folder.appendingPathComponent("\(assetName).glb")
        try GLBWriter.data(for: take, name: assetName).write(to: tmp)
        if FileManager.default.fileExists(atPath: out.path) { try FileManager.default.removeItem(at: out) }
        try FileManager.default.moveItem(at: tmp, to: out)
        try importScript.write(to: root.appendingPathComponent("import_effigy.py"), atomically: true, encoding: .utf8)
        return out
    }

    public static func safeName(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        return String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }

    public static let importScript = #"""
"""
Imports Effigy takes into this Unreal project.

Run in Unreal: Tools > Execute Python Script... and pick this file.
Needs the Python Editor Script Plugin (on by default in UE5).

- Every .glb in Effigy/Inbox/<Session>/ that hasn't been imported yet goes to
  /Game/Effigy/<Session>/. The first import creates the Effigy skeleton; later takes reuse it
  when this engine version allows, so all takes share the first take's skeleton.
- Bones are named like the UE5 Mannequin, so Unreal's IK Retargeter auto-maps them onto Manny,
  Quinn and MetaHumans (right-click an animation > Retarget Animations).
- Writes effigy_import_report.json next to this script. Safe to run again.
"""
import json
import os

import unreal

HERE = os.path.dirname(os.path.abspath(__file__))
INBOX = os.path.join(HERE, "Inbox")
STATE = os.path.join(HERE, "imported.json")
DEST_ROOT = "/Game/Effigy"

report = {"imported": [], "skipped": [], "errors": []}
done = {}
if os.path.exists(STATE):
    with open(STATE) as fh:
        done = json.load(fh)


def find_skeleton():
    path = done.get("__skeleton__")
    if path and unreal.EditorAssetLibrary.does_asset_exist(path.split(".")[0]):
        return unreal.EditorAssetLibrary.load_asset(path.split(".")[0])
    return None


def make_task(path, dest, skeleton):
    task = unreal.AssetImportTask()
    task.filename = path
    task.destination_path = dest
    task.automated = True
    task.replace_existing = True
    task.save = True
    if skeleton is not None:
        # Reuse the shared skeleton when the Interchange pipeline exposes it (UE 5.3+).
        try:
            pipeline = unreal.InterchangeGenericAssetsPipeline()
            props = pipeline.get_editor_property("common_skeletal_meshes_and_animations_properties")
            props.set_editor_property("skeleton", skeleton)
            props.set_editor_property("import_only_animations", True)
            task.set_editor_property("options", pipeline)
        except Exception as e:
            report["errors"].append("Couldn't reuse the shared skeleton (%s); importing with its own." % e)
    return task


def first_skeleton_from(paths):
    for p in paths:
        asset = unreal.EditorAssetLibrary.load_asset(p)
        if isinstance(asset, unreal.SkeletalMesh):
            return asset.get_editor_property("skeleton")
    return None


asset_tools = unreal.AssetToolsHelpers.get_asset_tools()
skeleton = find_skeleton()

for session in sorted(os.listdir(INBOX)) if os.path.isdir(INBOX) else []:
    folder = os.path.join(INBOX, session)
    if not os.path.isdir(folder):
        continue
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".glb"):
            continue
        path = os.path.join(folder, name)
        key = session + "/" + name
        stamp = os.path.getmtime(path)
        if done.get(key) == stamp:
            report["skipped"].append(key)
            continue
        dest = DEST_ROOT + "/" + session
        task = make_task(path, dest, skeleton)
        asset_tools.import_asset_tasks([task])
        paths = list(task.get_editor_property("imported_object_paths") or [])
        if not paths:
            report["errors"].append("Nothing imported from " + key)
            continue
        if skeleton is None:
            skeleton = first_skeleton_from(paths)
            if skeleton is not None:
                done["__skeleton__"] = skeleton.get_path_name()
        done[key] = stamp
        report["imported"].append({"file": key, "assets": paths})

with open(STATE, "w") as fh:
    json.dump(done, fh, indent=1)
with open(os.path.join(HERE, "effigy_import_report.json"), "w") as fh:
    json.dump(report, fh, indent=1)
unreal.log("[Effigy] Imported %d, skipped %d, %d problems. Report: effigy_import_report.json"
           % (len(report["imported"]), len(report["skipped"]), len(report["errors"])))
"""#
}
