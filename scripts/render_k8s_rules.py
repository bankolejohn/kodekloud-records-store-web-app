#!/usr/bin/env python3
"""Render config/monitoring/{alert,sli}_rules.yml into a PrometheusRule object.

The plain rule files stay the single source of truth: promtool tests run
against them (scripts/test_alert_rules.sh), and this script wraps the same
groups for the Prometheus Operator. Output goes to stdout:

    python3 scripts/render_k8s_rules.py | kubectl apply -f -
"""
import pathlib
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCES = ["config/monitoring/alert_rules.yml", "config/monitoring/sli_rules.yml"]

groups = []
for src in SOURCES:
    data = yaml.safe_load((ROOT / src).read_text())
    groups.extend(data["groups"])

rule = {
    "apiVersion": "monitoring.coreos.com/v1",
    "kind": "PrometheusRule",
    "metadata": {
        "name": "kodekloud-records",
        "namespace": "monitoring",
        "labels": {"app.kubernetes.io/part-of": "kodekloud-records"},
    },
    "spec": {"groups": groups},
}

yaml.safe_dump(rule, sys.stdout, sort_keys=False, width=1000)
