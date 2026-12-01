#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-3-Clause
"""The package names of the catalog's components.

appstreamcli compose reads a directory tree, so it cannot know which
Debian package a component belongs to -- but the store and every other
software catalog resolve a component to its package by that name. This
helper closes the gap on both ends of the composition:

  dep11.py map POOL-ROOT OUT   writes "component-id<TAB>package" lines for
                               the metainfo files the pool's .deb packages
                               carry; a component claimed by two packages
                               is an error
  dep11.py inject IN OUT MAP   adds <pkgname> to every component of the
                               composed catalog IN (gzip or plain), from
                               the map, and writes the plain catalog OUT;
                               a component no package claims is an error

Only the standard library is used; the catalog is treated as data, never
run.
"""

import gzip
import io
import os
import subprocess
import sys
import tarfile
import xml.etree.ElementTree as ET


class TarStream(io.RawIOBase):
    """A seekable-enough buffer over dpkg-deb --fsys-tarfile's output."""

    def __init__(self, data):
        self.data = data
        self.at = 0

    def readable(self):
        return True

    def seekable(self):
        return True

    def read(self, size=-1):
        part = self.data[self.at:] if size < 0 else self.data[self.at:self.at + size]
        self.at += len(part)
        return part

    def seek(self, offset, whence=0):
        if whence == 0:
            self.at = offset
        elif whence == 1:
            self.at += offset
        elif whence == 2:
            self.at = len(self.data) + offset
        return self.at


def fsys_tarfile(deb):
    listing = subprocess.run(
        ["dpkg-deb", "--fsys-tarfile", deb],
        check=True,
        stdout=subprocess.PIPE,
    ).stdout
    return tarfile.open(fileobj=TarStream(listing), mode="r:")


def package_field(deb, field):
    return subprocess.run(
        ["dpkg-deb", "-f", deb, field], check=True, stdout=subprocess.PIPE
    ).stdout.decode().strip()


def pool_debs(pool_root):
    debs = []
    for directory, _, files in os.walk(pool_root):
        for name in files:
            if name.endswith(".deb") and "-dbgsym_" not in name:
                debs.append(os.path.join(directory, name))
    return sorted(debs)


def write_map(pool_root, out):
    seen = {}
    for deb in pool_debs(pool_root):
        with fsys_tarfile(deb) as tar:
            members = [
                member
                for member in tar.getmembers()
                if member.isfile()
                and "/usr/share/metainfo/" in member.name
                and member.name.endswith(".xml")
            ]
            if not members:
                continue
            package = package_field(deb, "Package")
            for member in members:
                root = ET.fromstring(tar.extractfile(member).read())
                components = [root] if root.tag == "component" else list(root.iter("component"))
                for component in components:
                    identifier = component.findtext("id")
                    if not identifier:
                        continue
                    identifier = identifier.strip()
                    other = seen.get(identifier)
                    if other is not None and other != package:
                        raise SystemExit(
                            f"dep11: component {identifier} is claimed by both "
                            f"{other} and {package}"
                        )
                    seen[identifier] = package
    with open(out, "w", encoding="utf-8") as handle:
        for identifier, package in sorted(seen.items()):
            handle.write(f"{identifier}\t{package}\n")


def read_map(path):
    mapping = {}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line:
                continue
            identifier, _, package = line.partition("\t")
            if identifier and package:
                mapping[identifier] = package
    return mapping


def inject(source, destination, map_path):
    """Give every component of the composed catalog its package name."""
    mapping = read_map(map_path)
    opener = gzip.open if source.endswith(".gz") else open
    with opener(source, "rb") as handle:
        root = ET.fromstring(handle.read())
    missing = []
    for component in root.iter("component"):
        identifier = (component.findtext("id") or "").strip()
        package = mapping.get(identifier)
        if package is None:
            missing.append(identifier or "(no id)")
            continue
        for existing in component.findall("pkgname"):
            component.remove(existing)
        identifier_element = component.find("id")
        element = ET.Element("pkgname")
        element.text = package
        position = list(component).index(identifier_element) + 1 if identifier_element is not None else 0
        component.insert(position, element)
    if missing:
        raise SystemExit("dep11: no package claims these components: " + ", ".join(missing))
    with open(destination, "wb") as handle:
        handle.write(b'<?xml version="1.0" encoding="UTF-8"?>\n')
        ET.indent(root)
        ET.ElementTree(root).write(handle, encoding="utf-8", xml_declaration=False)
        handle.write(b"\n")


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "map":
        write_map(sys.argv[2], sys.argv[3])
    elif len(sys.argv) == 5 and sys.argv[1] == "inject":
        inject(sys.argv[2], sys.argv[3], sys.argv[4])
    else:
        raise SystemExit(__doc__)
