#!/usr/bin/env python3
"""The record of a picture that a browser test of this checkout takes.

  inputs <inputs.json>
      at the start of a run, before its build: the sha256 of every file of the
      checkout that git tracks or would track, secrets left out, and one hash
      over all of them
  record <picture.png> <inputs.json> <image reference> <container id> <test file>
         [--viewport <width>x<height>] [--browser <browser>] [<failure>…]
      at the end: writes <picture>.json beside the picture with the hashes of
      the picture and the test, the commit, the inputs of the start and the
      end, the browser and the viewport the picture was taken in, the full id
      of the container the browser talked to and the id of its image, as
      docker inspect reports it

The viewport is <width>x<height> in positive whole pixels and the browser one
of chromium, firefox and webkit; without them the record names 1280x800 and
chromium. A missing or invalid value refuses the record with exit 2.

The record is current only when the inputs did not change during the run, the
container id is 64 hex digits, its image is sha256: and 64 hex digits, and the
runner reported no failed observation; otherwise it says why it is not, and the
command ends with 1. The image reference is the tag of the run and only
describes the image.
"""
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys

CONTAINER_ID = re.compile(r"[0-9a-f]{64}")
IMAGE_ID = re.compile(r"sha256:[0-9a-f]{64}")
VIEWPORT = re.compile(r"([1-9][0-9]*)x([1-9][0-9]*)")
BROWSERS = ("chromium", "firefox", "webkit")
DEFAULT_VIEWPORT = "1280x800"
DEFAULT_BROWSER = "chromium"
# never read: environment files, keys, and the secret folders of the projects
SECRET_NAMES = re.compile(r"^(\.env.*|id_(rsa|dsa|ecdsa|ed25519).*|.*\.(key|pem|p12|pfx)|.*vault-password.*)$")
SECRET_FOLDERS = {"secrets", "danger"}


def git(*arguments):
    """The output of git in this checkout; a git that fails ends the command."""
    result = subprocess.run(["git", *arguments], capture_output=True)
    if result.returncode != 0:
        sys.exit(f"FAIL  git {' '.join(arguments)} ended with {result.returncode}: {result.stderr.decode().strip()}")
    return result.stdout


def secret(path):
    parts = path.split("/")
    return bool(SECRET_NAMES.match(parts[-1])) or any(part in SECRET_FOLDERS for part in parts[:-1])


def sha256(path):
    with open(path, "rb") as file:
        return hashlib.sha256(file.read()).hexdigest()


def inputs():
    """Every file git tracks or would track, without secrets, with its sha256."""
    listed = git("ls-files", "-z", "--cached", "--others", "--exclude-standard").split(b"\0")
    files = {}
    for name in sorted({entry.decode() for entry in listed if entry}):
        if secret(name):
            continue
        # a symbolic link counts by its target name; what it points to, maybe
        # outside the checkout, is never read
        if os.path.islink(name):
            files[name] = "symlink:" + os.readlink(name)
        else:
            files[name] = sha256(name) if os.path.isfile(name) else "missing"
    combined = hashlib.sha256("".join(f"{name}\0{digest}\n" for name, digest in files.items()).encode()).hexdigest()
    return {"files": files, "combined": combined}


def image_of(container):
    """The id of the image of the container, or the reason why there is none."""
    result = subprocess.run(["docker", "inspect", "--format", "{{.Image}}", container], capture_output=True, text=True)
    if result.returncode != 0:
        return None, f"docker inspect of the container {container} ended with {result.returncode}: {result.stderr.strip()}"
    image = result.stdout.strip()
    if not IMAGE_ID.fullmatch(image):
        return None, f"docker inspect reported the image «{image}» of the container {container}, which is no sha256: id"
    return image, None


def refuse(message):
    """Ends the command with exit 2 before any record is written."""
    print(f"FAIL  {message}", file=sys.stderr)
    sys.exit(2)


def options(arguments):
    """The viewport, the browser and the failures of the arguments after the test file."""
    viewport, browser, failures = DEFAULT_VIEWPORT, DEFAULT_BROWSER, []
    index = 0
    while index < len(arguments):
        argument = arguments[index]
        if argument in ("--viewport", "--browser"):
            if index + 1 >= len(arguments) or arguments[index + 1].startswith("--"):
                refuse(f"{argument} needs a value")
            value = arguments[index + 1]
            if argument == "--viewport":
                if not VIEWPORT.fullmatch(value):
                    refuse(f"--viewport «{value}» is no <width>x<height> in positive whole pixels, such as 1280x800")
                viewport = value
            else:
                if value not in BROWSERS:
                    refuse(f"--browser «{value}» is none of {', '.join(BROWSERS)}")
                browser = value
            index += 2
        else:
            failures.append(argument)
            index += 1
    width, height = (int(part) for part in VIEWPORT.fullmatch(viewport).groups())
    return {"width": width, "height": height}, browser, failures


def record(picture, start_file, reference, container, test, arguments):
    viewport, browser, failures = options(arguments)
    reasons = list(failures)
    try:
        with open(start_file, encoding="utf-8") as file:
            start = json.load(file)
    except (OSError, ValueError) as error:
        start = {"files": {}, "combined": None}
        reasons.append(f"the inputs of the start could not be read: {error}")
    end = inputs()
    changed = sorted(name for name in set(start["files"]) | set(end["files"])
                     if start["files"].get(name) != end["files"].get(name))
    if start["combined"] is not None and changed:
        reasons.append(f"the inputs changed during the run: {', '.join(changed)}")
    image = None
    if not CONTAINER_ID.fullmatch(container):
        reasons.append(f"the container id «{container}» is not 64 hex digits")
    else:
        image, reason = image_of(container)
        if reason:
            reasons.append(reason)
    result = {
        "current": not reasons,
        "reasons": reasons,
        "picture": os.path.basename(picture),
        "picture_sha256": sha256(picture),
        "taken_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "browser": browser,
        "viewport": viewport,
        "image_reference": reference,
        "image_id": image,
        "container_id": container if CONTAINER_ID.fullmatch(container) else None,
        "test": test,
        "test_sha256": sha256(test),
        "commit": git("rev-parse", "HEAD").decode().strip(),
        "inputs_combined_at_start": start["combined"],
        "inputs_combined_at_end": end["combined"],
        "inputs_changed": changed,
        "inputs": start["files"],
    }
    with open(os.path.splitext(picture)[0] + ".json", "w", encoding="utf-8") as file:
        json.dump(result, file, indent=2)
        file.write("\n")
    if reasons:
        print("FAIL  the picture " + os.path.basename(picture) + " is not current: " + "; ".join(reasons))
        return 1
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "inputs":
        with open(sys.argv[2], "w", encoding="utf-8") as output:
            json.dump(inputs(), output, indent=2)
            output.write("\n")
    elif len(sys.argv) >= 7 and sys.argv[1] == "record":
        sys.exit(record(*sys.argv[2:7], sys.argv[7:]))
    else:
        sys.exit(__doc__)
