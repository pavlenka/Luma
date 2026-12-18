#!/usr/bin/env python3
"""Summarize the opt-in local FSEvents/catalog/UI integration run."""
import json
import math
import sys
from collections import defaultdict
from pathlib import Path

log = Path(sys.argv[1]).read_text()
assert 'HARNESS_SUCCESS count=50263 selection_and_order=true' in log, 'Integration did not complete'
assert log.count('HARNESS_SCAN_ACTIVE true') == 30, 'Scan was not active for all 30 samples'
rows = defaultdict(dict)
for line in log.splitlines():
    parts = line.split('\t')
    if len(parts) == 4 and parts[0] == 'LUMA_METRIC' and '/measure-' in parts[3]:
        rows[parts[3]].setdefault(parts[1], float(parts[2]))
report = {'photos': 50000, 'directories': 10000, 'unit': 'ms', 'phases': {}}
for phase, limit in [('idle', 500), ('scan', 1000)]:
    metrics = {}
    for stage in ['event', 'catalog', 'published', 'layout']:
        values = sorted((row[stage] - row['created']) * 1000 for path, row in rows.items()
                        if '/measure-' + phase + '-' in path and stage in row and 'created' in row)
        assert len(values) == 30, f'{phase}/{stage}: expected 30 samples, found {len(values)}'
        metrics[stage] = {'n': len(values), 'p50': round(values[len(values) // 2], 2),
                          'p95': round(values[math.ceil(len(values) * .95) - 1], 2), 'max': round(max(values), 2)}
    report['phases'][phase] = metrics
    assert metrics['layout']['p95'] < limit, f'{phase}: p95 exceeds {limit} ms'
print(json.dumps(report, indent=2))
