#!/usr/bin/env python3
"""Semantic diff of two CloudFormation templates, ignoring formatting
and Description fields. Usage: semantic-diff.py repo.yml live.yml"""
import sys
import yaml


class CfnLoader(yaml.SafeLoader):
    pass


def _intrinsic(loader, suffix, node):
    if isinstance(node, yaml.ScalarNode):
        value = loader.construct_scalar(node)
    elif isinstance(node, yaml.SequenceNode):
        value = loader.construct_sequence(node, deep=True)
    else:
        value = loader.construct_mapping(node, deep=True)
    key = "Ref" if suffix == "Ref" else f"Fn::{suffix}"
    if suffix == "GetAtt" and isinstance(value, str):
        value = value.split(".", 1)
    return {key: value}


CfnLoader.add_multi_constructor("!", _intrinsic)


def load(path):
    with open(path) as f:
        return yaml.load(f, Loader=CfnLoader)


def strip_descriptions(obj):
    if isinstance(obj, dict):
        return {k: strip_descriptions(v) for k, v in obj.items()
                if k != "Description"}
    if isinstance(obj, list):
        return [strip_descriptions(v) for v in obj]
    return obj


def diff(a, b, path=""):
    if type(a) is not type(b):
        # YAML 1.1 booleans/ints vs JSON types can differ cosmetically
        if str(a) == str(b):
            return
        print(f"{path}: {a!r} != {b!r}")
        return
    if isinstance(a, dict):
        for k in sorted(set(a) | set(b)):
            if k not in a:
                print(f"{path}.{k}: only in live")
            elif k not in b:
                print(f"{path}.{k}: only in repo")
            else:
                diff(a[k], b[k], f"{path}.{k}")
    elif isinstance(a, list):
        if len(a) != len(b):
            print(f"{path}: list length {len(a)} != {len(b)}")
        for i, (x, y) in enumerate(zip(a, b)):
            diff(x, y, f"{path}[{i}]")
    elif a != b:
        # BuildSpec is a big string; show only differing lines
        if isinstance(a, str) and "\n" in a:
            la, lb = a.splitlines(), b.splitlines()
            for line in la:
                if line not in lb:
                    print(f"{path} repo-only line: {line}")
            for line in lb:
                if line not in la:
                    print(f"{path} live-only line: {line}")
        else:
            print(f"{path}: {a!r} != {b!r}")


repo = strip_descriptions(load(sys.argv[1]))
live = strip_descriptions(load(sys.argv[2]))
diff(repo, live)
print("done")
