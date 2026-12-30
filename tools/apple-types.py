#!/usr/bin/python3
"""Writes App/AppleTypes.swift: every number and event type in Apple's HealthKit headers, with units and value names.

    tools/apple-types.py      # run again after an Xcode update to pick up new types
"""
import re, subprocess
from pathlib import Path

SDK = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], check=True, capture_output=True, text=True).stdout.strip()
HEADERS = Path(SDK) / "System/Library/Frameworks/HealthKit.framework/Headers"
OLDEST_IOS = 18.0   # the app's deployment target
UNITS = {"HeartRate": "count/min", "RespiratoryRate": "count/min", "UVExposure": "count"}   # clearer than Apple's, or missing
# The one type whose real identifier differs from its name in the headers.
RENAMED = {"EnvironmentalAudioExposureEvent": "AudioExposureEvent"}
ENUMS = ["HKWorkoutActivityType", "HKWorkoutEventType", "HKElectrocardiogramClassification", "HKElectrocardiogramSymptomsStatus",
         "HKStateOfMindKind", "HKStateOfMindLabel", "HKStateOfMindAssociation", "HKMedicationDoseEventLogStatus",
         "HKBiologicalSex", "HKBloodType", "HKFitzpatrickSkinType", "HKWheelchairUse"]


def words(name):
    return re.sub(r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", " ", name).lower()


def enum(text, name):
    body = re.search(r"NS_(?:CLOSED_)?ENUM\(NSU?Integer, " + name + r"\)[^{]*\{(.*?)\n\}", text, re.S)[1]
    body = re.sub(r"/\*.*?\*/|//[^\n]*", "", body, flags=re.S)
    values, names, at = {}, {}, -1
    for case in re.finditer(r"^\s*(HK\w+)([^\n]*)", body, re.M):
        given = re.search(r"=\s*(\w+)", case[2])
        at = at + 1 if not given else int(given[1], 0) if given[1][0].isdigit() else values[given[1]]
        values[case[1]] = at
        if at not in names or "DEPRECATED" not in case[2]:
            names[at] = words(case[1][len(name):])
    return names


text = "\n".join(p.read_text(errors="replace") for p in sorted(HEADERS.glob("*.h")))
quantities, categories = [], []
for line in (HEADERS / "HKTypeIdentifiers.h").read_text().splitlines():
    m = re.match(r"HK_EXTERN HK(Quantity|Category)TypeIdentifier const HK\w+?TypeIdentifier(\w+)", line)
    if not m or "DEPRECATED" in line or float(re.search(r"ios\((\d+\.\d+)", line)[1]) > OLDEST_IOS:
        continue
    note = line.split("//")[-1].strip()
    if m[1] == "Quantity":
        quantities.append((m[2], UNITS.get(m[2]) or note.split(",")[0].strip()))
    else:
        categories.append((RENAMED.get(m[2], m[2]), note))

enums = {n: enum(text, n) for n in ENUMS + sorted({v for _, v in categories if v != "HKCategoryValue"})}
out = ["// Written by tools/apple-types.py from Apple's headers. Don't edit.", "", "enum AppleTypes {",
       "    /// Name and unit.", "    static let quantities: [(String, String)] = ["]
out += [f'        ("{n}", "{u}"),' for n, u in quantities]
out += ["    ]", "    /// Name, and which of `names` its values use.", "    static let categories: [(String, String)] = ["]
out += [f'        ("{n}", "{v}"),' for n, v in categories]
out += ["    ]", "    static let names: [String: [Int: String]] = ["]
for n, cases in enums.items():
    out += [f'        "{n}": [' + ", ".join(f'{k}: "{v}"' for k, v in sorted(cases.items())) + "],"]
out += ["    ]", "}", ""]
(Path(__file__).parent.parent / "App/AppleTypes.swift").write_text("\n".join(out))
print(len(quantities), "number types,", len(categories), "event types")
