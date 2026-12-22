#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -f "$tmp/main.swift"; rmdir "$tmp"' EXIT
{
  echo 'import Foundation'
  sed -n '/^struct AssistantProfile: /,/^struct AssistantProfileResponse: /{ /^struct AssistantProfileResponse: /!p; }' Ferry/Ferry/Models.swift
  cat <<'SWIFT'
let known = [("chief","总管"),("helper","助手"),("workbuddy","WorkBuddy"),("intel","情报员"),("muse","muse联络员")]
func profile(_ id: String, _ route: String, deleted: Bool = false) -> AssistantProfile {
    AssistantProfile(id: id, routeName: route, displayName: id == "chief" ? "星禾" : route,
                     avatarText: "", colorIndex: 0, hidden: false, deleted: deleted, revision: 1)
}
func valid(_ profiles: [AssistantProfile]) -> Bool {
    AssistantProfilesSnapshot(revision: 2, profiles: profiles)
        .validIdentities(required: ["chief","helper"], builtIns: known)
}
let base = [profile("chief","总管"), profile("helper","助手")]
let custom = profile("a_custom","镜稿")
precondition(valid(base + [custom]))
precondition(valid(known.map { profile($0.0,$0.1) } + [custom]))
precondition(valid(base + [profile("intel","情报员", deleted: true)]))
precondition(!valid(base + [custom,custom]))
precondition(!valid([base[0],custom]))
precondition(!valid([base[1],profile("chief","星禾")]))
precondition(!valid([base[0],profile("helper","助手",deleted: true)]))
precondition(!valid(base + [profile("muse","镜稿")]))
print("Assistant profile tests passed")
SWIFT
} > "$tmp/main.swift"
swift "$tmp/main.swift"
