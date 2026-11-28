"""Generate stable, per-user MSI components for the complete signed AOT payload."""
import argparse
import hashlib
from pathlib import Path
import xml.etree.ElementTree as ET
import uuid

NS = "http://wixtoolset.org/schemas/v4/wxs"
ET.register_namespace("", NS)


def element(parent, tag, **attributes):
    return ET.SubElement(parent, f"{{{NS}}}{tag}", attributes)


def identifier(prefix, relative):
    return prefix + hashlib.sha256(relative.as_posix().lower().encode()).hexdigest()[:24]


def harvest(source, output):
    source = source.resolve(strict=True)
    root = ET.Element(f"{{{NS}}}Wix")
    fragment = element(root, "Fragment")
    install = element(fragment, "DirectoryRef", Id="INSTALLFOLDER")
    group = element(fragment, "ComponentGroup", Id="Payload")
    directories = {Path("."): install}
    removed = set()
    for path in sorted(source.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Installer payload must not contain links: {path}")
        if not path.is_file():
            continue
        relative = path.relative_to(source)
        parent = relative.parent
        for directory in reversed([parent, *parent.parents]):
            if directory not in directories:
                directories[directory] = element(directories[directory.parent], "Directory",
                                                  Id=identifier("dir", directory), Name=directory.name)
        component_id = identifier("cmp", relative)
        component = element(directories[parent], "Component", Id=component_id,
                            Guid=str(uuid.uuid5(uuid.UUID("9bb506ae-c1b3-4459-84fd-389238abec52"),
                                                relative.as_posix().lower())))
        element(component, "File", Id="BubuZipExe" if relative.as_posix() == "BubuZip.exe" else identifier("file", relative),
                Source=str(path), Name=path.name)
        # HKCU key paths make repair/removal valid for files under a user profile (ICE38).
        element(component, "RegistryValue", Root="HKCU", Key=r"Software\BubuZip\Installer\Files",
                Name=component_id, Type="integer", Value="1", KeyPath="yes")
        for directory in [parent, *parent.parents]:
            if directory not in removed:
                element(component, "RemoveFolder", Id=identifier("remove", directory), On="uninstall",
                        Directory="INSTALLFOLDER" if directory == Path(".") else identifier("dir", directory))
                removed.add(directory)
        element(group, "ComponentRef", Id=component_id)
    ET.indent(root)
    output.write_bytes(ET.tostring(root, encoding="utf-8", xml_declaration=True))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    harvest(args.source, args.output)
