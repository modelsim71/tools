#!/usr/bin/python3
import os
import re
import sys
import time
import argparse
import subprocess
import traceback

from lxml import etree
from proton import Message
from proton.utils import BlockingConnection
from proton import SSLDomain
from proton import SSL as pSSL
import OpenSSL.SSL
from OpenSSL import crypto

# from dw_publish import sender, conn

# environment
BASE_PATH = os.getcwd()
DATA_PATH = os.path.join(BASE_PATH, "data")
CONF_PATH = os.path.join(BASE_PATH, "etc")

IMAGE = "registry.gitlab.com/redhat/centos-stream/tests/kernel/kernel-qe-tools/kernel-qe-tools:production"
# Service account cert and key required to send the message
CERT = os.path.join(CONF_PATH, "kernel-qe.crt")
KEY = os.path.join(CONF_PATH, "kernel-qe.key")
CACERT = os.path.join(CONF_PATH, "2022-IT-Root-CA.pem")
# UMB message topic to send DataWarehouse results
TOPIC = "topic://VirtualTopic.eng.cki.results"


# functions
def wrap_retry(max_times=3, seconds=1):
    def decorator(func):
        def wrapper(self, *args, **kwargs):
            for cnt in range(max_times):
                try:
                    return func(self, *args, **kwargs)
                except Exception as e:
                    if cnt < (max_times - 1):
                        time.sleep(seconds)
                    else:
                        return None

        return wrapper

    return decorator


def command(cmd):
    try:
        with subprocess.Popen(cmd, shell=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
            rc = proc.returncode
            output = proc.stdout.read()
            return rc, output
    except Exception as e:
        traceback.print_exc()


def open_umb():
    try:
        with open(CERT, encoding="utf-8") as f:
            contents = f.read()
            cert = crypto.load_certificate(crypto.FILETYPE_PEM, contents)
        with open(KEY, encoding="utf-8") as f:
            contents = f.read()
            key = crypto.load_privatekey(crypto.FILETYPE_PEM, contents)
    except IOError:
        print("Failed to load DataWarehouse cert - likely bad kernel-ci path")

    ctx = OpenSSL.SSL.Context(OpenSSL.SSL.TLSv1_METHOD)
    ctx.use_privatekey(key)
    ctx.use_certificate(cert)
    # Will raise on any key mismatch errors:
    ctx.check_privatekey()

    # Verify SSL is available and initialize SSLDomain
    # Details: https://packetstormsecurity.com/files/136403/Apache-Qpid-Proton-0.12.0-SSL-Failure.html
    if not pSSL.present():
        print("Proton SSL is not present on this machine - cannot upload to DataWarehouse")
        print("This host is most likely missing the dependencies required by dw_publish.py")
        sys.exit(1)
    ssl = SSLDomain(SSLDomain.MODE_CLIENT)
    ssl.set_credentials(CERT, KEY, None)
    ssl.set_trusted_ca_db(CACERT)
    ssl.set_peer_authentication(SSLDomain.VERIFY_PEER)

    conn = BlockingConnection("amqps://umb.api.redhat.com:5671", ssl_domain=ssl)
    sender = conn.create_sender(TOPIC)
    return conn, sender


def close_umb(conn):
    conn.close()


@wrap_retry(3, 10)
def publish_umb(sender, checkout, outfile, job):
    msg_prop = {"type": "brew-build", "id": checkout}
    with open(outfile, encoding="utf-8") as f:
        msg_body = f.read()

    if sender.send(Message(properties=msg_prop, body=msg_body)):
        print(f"DataWarehouse {job} results UMB message sentsuccessfully")
    else:
        print(f"DataWarehouse {job} results UMB message failed to send")


parser = argparse.ArgumentParser()
parser.add_argument("--checkout", dest="checkout", required=True, type=str)
parser.add_argument("--nvr", dest="nvr", required=True, type=str)
parser.add_argument("--job", dest="job", required=False, nargs="+")
parser.add_argument("--wb", dest="wb", required=False, type=str)
parser.add_argument("--owner", dest="owner", required=False, type=str)
parser.add_argument("--driver", dest="driver", required=False, type=str)
parser.add_argument("--side", dest="side", required=False, type=str)
parser.add_argument("--update", action="store_true", required=False)

args = parser.parse_args()

checkout = args.checkout
nvr = args.nvr

rc, _ = command(f"podman inspect -f '{{.RepoTags}}' {IMAGE}")
if rc or args.update:
    command(f"podman image pull {IMAGE}")

if not args.driver:
    if args.side == "client":
        test_side = 2
    else:
        test_side = 1

if args.job:
    jobs = args.job
elif args.wb and args.owner:
    cmd = "" if not args.wb else f" -w {args.wb}"
    cmd += "" if not args.wb else f" -w {args.wb}"
    cmd = "bkr job-list" + cmd + " --format list"
    _, o = command(cmd)
    jobs = bytes.decode(o, encoding="utf8").splitlines()
else:
    print("Unspecified job id or whiteboard")
    sys.exit(1)

try:
    conn, sender = open_umb()
except Exception as e:
    print("open_umb failed")
    sys.exit(1)

try:
    for job in jobs:
        command(f"bkr job-results {job} > {DATA_PATH}/job.orig.xml")
        tree = etree.parse(f"{DATA_PATH}/job.orig.xml")
        driver = tree.xpath(f"//recipe[{test_side}]//param[@name='NIC_DRIVER']/@value")[0]
        parts = nvr.split("-")
        new_nvr = parts[0] + f"-{driver}-" + "-".join(parts[1:])

        formatted = etree.tostring(tree, pretty_print=True, encoding="unicode")
        formatted = re.sub(r"http.*#", "", formatted)
        formatted = re.sub(r"git.*#", "", formatted)
        with open(f"{DATA_PATH}/job.xml", "w") as f:
            f.write(formatted)

        cmd = (
            f"podman run -v {DATA_PATH}:/output:Z -w /output --rm {IMAGE} bkr2kcidb "
            f"create --nvr {new_nvr} --contact network-qe@redhat.com -i ./job.xml -c {checkout} -o ./output.json"
        )
        command(cmd)
        outfile = os.path.join(DATA_PATH, "output.json")
        publish_umb(sender, checkout, outfile, job)
        os.system(f"rm -rf {DATA_PATH}/*")
except Exception as e:
    traceback.print_exc()
finally:
    close_umb(conn)
