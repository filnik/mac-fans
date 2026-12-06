"""Sign the final stapled DMG and check the enclosure that Sparkle will read."""
import base64
from pathlib import Path
import plistlib
import subprocess
import sys
import xml.etree.ElementTree as ET


NAMESPACE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NAMESPACE)
SPARKLE = "{" + NAMESPACE + "}"


def release_url(version, dmg):
    if dmg.name != f"Fan-Monitor-{version}.dmg":
        raise ValueError("DMG filename does not match the bundle version")
    return f"https://github.com/filnik/mac-fans/releases/download/v{version}/{dmg.name}"


def verify(feed, dmg, info, sign_update):
    root = ET.parse(feed).getroot()
    items = root.findall("./channel/item")
    if root.tag != "rss" or len(items) != 1:
        raise ValueError("expected an RSS feed with one release")
    item = items[0]
    fields = {"version": "CFBundleVersion", "shortVersionString": "CFBundleShortVersionString",
              "minimumSystemVersion": "LSMinimumSystemVersion"}
    for tag, key in fields.items():
        if item.findtext(SPARKLE + tag) != info[key]:
            raise ValueError(f"{tag} does not match the bundle")
    enclosures = item.findall("enclosure")
    if len(enclosures) != 1:
        raise ValueError("expected one enclosure")
    enclosure = enclosures[0]
    if (enclosure.get("url") != release_url(info["CFBundleShortVersionString"], dmg)
            or enclosure.get("length") != str(dmg.stat().st_size)):
        raise ValueError("enclosure URL or length does not match the DMG")
    signature = enclosure.attrib[SPARKLE + "edSignature"]
    if len(base64.b64decode(signature, validate=True)) != 64:
        raise ValueError("invalid EdDSA signature in enclosure")
    subprocess.run([sign_update, "--verify", dmg, signature], check=True)


def publish_feed(plist, dmg, feed, sign_update):
    with plist.open("rb") as source:
        info = plistlib.load(source)
    version = info["CFBundleShortVersionString"]
    url = release_url(version, dmg)
    signature = subprocess.check_output([sign_update, "-p", dmg], text=True).strip()
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Fan Monitor"
    ET.SubElement(channel, "link").text = info["SUFeedURL"]
    ET.SubElement(channel, "description").text = "Fan Monitor updates"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Fan Monitor {version}"
    ET.SubElement(item, SPARKLE + "version").text = info["CFBundleVersion"]
    ET.SubElement(item, SPARKLE + "shortVersionString").text = version
    ET.SubElement(item, SPARKLE + "minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    ET.SubElement(item, "enclosure", {"url": url, "length": str(dmg.stat().st_size),
                                      "type": "application/octet-stream", SPARKLE + "edSignature": signature})
    ET.indent(rss)
    ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
    verify(feed, dmg, info, sign_update)


if __name__ == "__main__":
    publish_feed(*(Path(arg) for arg in sys.argv[1:]))
