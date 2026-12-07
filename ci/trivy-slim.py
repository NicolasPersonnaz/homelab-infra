#!/usr/bin/env python3
"""Allège un rapport Trivy JSON avant l'import dans DefectDojo (limite de 100 Mo) :
description et références tronquées, liste complète des paquets retirée.
Affiche un résumé : nombre de failles par sévérité, dont celles qui ont un correctif."""
import collections
import json
import sys

KEEP = {"VulnerabilityID", "PkgName", "PkgPath", "PkgIdentifier", "InstalledVersion", "FixedVersion", "Status",
        "Severity", "SeveritySource", "Title", "Description", "PrimaryURL", "References", "CVSS", "CweIDs",
        "PublishedDate", "LastModifiedDate"}

path = sys.argv[1]
counts, fixable = collections.Counter(), 0
with open(path) as f:
    report = json.load(f)
for result in report.get("Results") or []:
    vulns = []
    for v in result.get("Vulnerabilities") or []:
        v = {k: val for k, val in v.items() if k in KEEP}
        v["Description"] = (v.get("Description") or "")[:600]
        v["References"] = (v.get("References") or [])[:3]
        counts[v.get("Severity", "UNKNOWN")] += 1
        fixable += bool(v.get("FixedVersion"))
        vulns.append(v)
    if vulns:
        result["Vulnerabilities"] = vulns
    result.pop("Packages", None)
with open(path, "w") as f:
    json.dump(report, f, separators=(",", ":"))

print(f"{sum(counts.values())} failles (" + ", ".join(f"{sev} {counts[sev]}" for sev in
      ("CRITICAL", "HIGH", "MEDIUM", "LOW", "UNKNOWN") if counts[sev]) + f"), dont {fixable} corrigeables")
