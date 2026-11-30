#!/usr/bin/env python3
"""
Compress completed past-month correlation logs (.gz), prune archives older than
RETENTION_MONTHS (default 13), and mirror monthly correlation files to SeaweedFS S3.
"""
from __future__ import annotations

import gzip
import os
import pathlib
import re
import shutil
import sys
from datetime import datetime, timezone

import boto3
from botocore.client import Config
from botocore.exceptions import ClientError

ROOT_DIR = pathlib.Path(__file__).resolve().parents[2]
LOG_DIR = pathlib.Path(os.environ.get("LOG_DIR", "/var/log/macprod-correlation"))
GROUP_VARS = ROOT_DIR / "infra" / "ansible" / "group_vars" / "all.yml"

S3_ENDPOINT = os.environ.get("S3_ENDPOINT", "http://192.168.67.10:8333")
S3_BUCKET = os.environ.get("S3_BUCKET", "assets-storage")
S3_PREFIX = os.environ.get("S3_PREFIX", "host-correlation").strip("/")
RETENTION_MONTHS = int(os.environ.get("RETENTION_MONTHS", "13"))

RAW_RE = re.compile(r"^corr-(\d{4}-\d{2})\.(csv|jsonl)$")
GZ_RE = re.compile(r"^corr-(\d{4}-\d{2})\.(csv|jsonl)\.gz$")


def _read_s3_creds() -> tuple[str, str]:
    ak = os.environ.get("S3_ACCESS_KEY", "")
    sk = os.environ.get("S3_SECRET_KEY", "")
    if ak and sk:
        return ak, sk
    if GROUP_VARS.is_file():
        text = GROUP_VARS.read_text(encoding="utf-8")
        m_ak = re.search(r"^s3_access_key:\s*(.+)$", text, re.MULTILINE)
        m_sk = re.search(r"^s3_secret_key:\s*(.+)$", text, re.MULTILINE)
        if m_ak and m_sk:
            return m_ak.group(1).strip().strip("'\""), m_sk.group(1).strip().strip("'\"")
    raise RuntimeError("Missing SeaweedFS S3 credentials (set S3_ACCESS_KEY/S3_SECRET_KEY or group_vars/all.yml)")


def _month_index(ym: str) -> int:
    year, month = ym.split("-")
    return int(year) * 12 + int(month)


def _compress_past_months(current_ym: str) -> int:
    compressed = 0
    for path in sorted(LOG_DIR.iterdir()):
        m = RAW_RE.match(path.name)
        if not m or m.group(1) == current_ym:
            continue
        gz_path = path.with_name(path.name + ".gz")
        tmp_gz = path.with_name(path.name + ".gz.tmp")
        with open(path, "rb") as src, gzip.open(tmp_gz, "wb", compresslevel=6) as dst:
            shutil.copyfileobj(src, dst)
        os.replace(tmp_gz, gz_path)
        path.unlink()
        compressed += 1
    return compressed


def _prune_old_archives(current_ym: str) -> int:
    pruned = 0
    cur_idx = _month_index(current_ym)
    for path in sorted(LOG_DIR.iterdir()):
        m = GZ_RE.match(path.name)
        if not m:
            continue
        if cur_idx - _month_index(m.group(1)) > RETENTION_MONTHS:
            path.unlink()
            pruned += 1
    return pruned


def _sync_to_s3() -> tuple[int, int]:
    ak, sk = _read_s3_creds()
    s3 = boto3.client(
        "s3",
        endpoint_url=S3_ENDPOINT,
        aws_access_key_id=ak,
        aws_secret_access_key=sk,
        region_name="us-east-1",
        config=Config(signature_version="s3v4", s3={"addressing_style": "path"}),
    )
    existing_buckets = {b["Name"] for b in s3.list_buckets().get("Buckets", [])}
    if S3_BUCKET not in existing_buckets:
        s3.create_bucket(Bucket=S3_BUCKET)

    uploaded = 0
    skipped = 0
    for path in sorted(LOG_DIR.iterdir()):
        if not (RAW_RE.match(path.name) or GZ_RE.match(path.name)):
            continue
        key = f"{S3_PREFIX}/{path.name}" if S3_PREFIX else path.name
        local_size = path.stat().st_size
        # Skip immutable .gz files only if remote object already matches exact byte size
        if path.name.endswith(".gz"):
            try:
                head = s3.head_object(Bucket=S3_BUCKET, Key=key)
                if int(head.get("ContentLength", -1)) == local_size:
                    skipped += 1
                    continue
            except ClientError:
                pass
        s3.upload_file(str(path), S3_BUCKET, key)
        uploaded += 1
    return uploaded, skipped


def main() -> int:
    if not LOG_DIR.is_dir():
        print(f"[backup] LOG_DIR does not exist yet: {LOG_DIR}", file=sys.stderr)
        return 1

    now_utc = datetime.now(timezone.utc)
    current_ym = now_utc.strftime("%Y-%m")
    compressed = _compress_past_months(current_ym)
    pruned = _prune_old_archives(current_ym)
    uploaded, skipped = _sync_to_s3()
    print(
        f"[{now_utc.strftime('%Y-%m-%dT%H:%M:%SZ')}] "
        f"compressed={compressed} pruned={pruned} uploaded={uploaded} skipped_gz={skipped} "
        f"target=s3://{S3_BUCKET}/{S3_PREFIX}/"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
