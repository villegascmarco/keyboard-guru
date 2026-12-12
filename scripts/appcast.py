"""Writes the Sparkle feed: the previously published entries plus a new version on top.

Called by scripts/release.sh; see there for the arguments' sources.
"""
import argparse
import email.utils
import os
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)


def sparkle(tag):
    return f"{{{SPARKLE}}}{tag}"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--previous", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--version", required=True)
    p.add_argument("--build", required=True)
    p.add_argument("--url", required=True)
    p.add_argument("--length", required=True)
    p.add_argument("--signature", required=True)
    a = p.parse_args()

    if os.path.exists(a.previous):
        rss = ET.parse(a.previous).getroot()
        channel = rss.find("channel")
    else:
        rss = ET.Element("rss", {"version": "2.0"})
        channel = ET.SubElement(rss, "channel")
        ET.SubElement(channel, "title").text = "Keyboard Guru"

    # Re-releasing a version replaces its entry.
    for item in channel.findall("item"):
        if item.findtext(sparkle("version")) == a.build or \
                item.findtext(sparkle("shortVersionString")) == a.version:
            channel.remove(item)

    item = ET.Element("item")
    ET.SubElement(item, "title").text = f"Version {a.version}"
    ET.SubElement(item, "pubDate").text = email.utils.formatdate(usegmt=True)
    ET.SubElement(item, sparkle("version")).text = a.build
    ET.SubElement(item, sparkle("shortVersionString")).text = a.version
    ET.SubElement(item, sparkle("minimumSystemVersion")).text = "14.0"
    ET.SubElement(item, "enclosure", {
        "url": a.url,
        "length": a.length,
        "type": "application/octet-stream",
        sparkle("edSignature"): a.signature,
    })

    # Newest first, after the channel's own elements.
    first = next((i for i, e in enumerate(channel) if e.tag == "item"), len(channel))
    channel.insert(first, item)

    ET.indent(rss)
    ET.ElementTree(rss).write(a.out, encoding="utf-8", xml_declaration=True)


if __name__ == "__main__":
    main()
