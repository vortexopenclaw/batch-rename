#!/usr/bin/env python3
"""Stage one published release's verified bytes as the update Worker's static assets.

  stage-worker.py RELEASE_DIR [--worker DIR]

RELEASE_DIR holds the downloaded manifest.json and archive. Run verify-release first:
this checks consistency with the pinned RELEASE_TAG and the checksum, not signatures.
"""
import argparse
import hashlib
import json
import pathlib
import re
import shutil
import sys


def fail(message):
    print('stage-worker: ' + message, file=sys.stderr)
    raise SystemExit(1)


def stage(release, worker):
    tag = json.loads((worker / 'wrangler.json').read_text())['vars']['RELEASE_TAG']
    raw = (release / 'manifest.json').read_bytes()
    manifest = json.loads(raw)
    version = manifest.get('version')
    if tag not in (f'v{version}', f'v{version}-beta'):
        fail(f'manifest version {version!r} does not match RELEASE_TAG {tag!r}')
    match = re.fullmatch(r'batch-rename/releases/(batch-rename-[A-Za-z0-9_-]+\.zip)', manifest.get('assetKey', ''))
    if not match:
        fail('unsafe assetKey')
    archive = (release / match.group(1)).read_bytes()
    if hashlib.sha256(archive).hexdigest() != manifest.get('sha256'):
        fail('archive checksum does not match manifest')
    public = worker / 'public'
    if public.exists():
        shutil.rmtree(public)
    public.mkdir()
    (public / 'manifest.json').write_bytes(raw)
    (public / match.group(1)).write_bytes(archive)
    print(f'Staged {tag}: {match.group(1)}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('release', type=pathlib.Path)
    parser.add_argument('--worker', type=pathlib.Path, default=pathlib.Path(__file__).resolve().parent.parent / 'workers/batch-rename')
    args = parser.parse_args()
    stage(args.release, args.worker)
