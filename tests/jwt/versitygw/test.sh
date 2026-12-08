#!/bin/bash

set -e

SCRIPT="$(readlink -f "$0")"
SCRIPTPATH="$(dirname "${SCRIPT}")"
BASEPATH="${SCRIPTPATH}/../../../"

cd "${BASEPATH}"
make
kubectl cp -c main aws-spiffe-workload-helper test-0:/tmp/aws-spiffe-workload-helper

echo "Starting tests that should work..."
kubectl exec -i test-0 -c main -- bash -c 'echo "hello from $(date)" > hello.txt'
kubectl exec -i test-0 -c main -- bash -c 'aws --endpoint-url https://versitygw.versitygw:7070 s3 cp hello.txt s3://data/test/hello.txt'
kubectl exec -i test-0 -c main -- bash -c 'aws --endpoint-url https://versitygw.versitygw:7070 s3 cp s3://data/test/hello.txt hello2.txt'
kubectl exec -i test-0 -c main -- bash -c 'cat hello2.txt | grep "hello from "'

echo "Starting tests that should fail..."
set +e
kubectl exec -i test-0 -c main -- bash -c 'aws --endpoint-url https://versitygw.versitygw:7070 s3 cp hello.txt s3://data/other/hello.txt'
res=$?
if [ $res -eq 1 ]; then
	echo "Test failed as expected. Moving on..."
else
	echo "Test should have failed but didn't..."
	exit 1
fi

# --- restic: append-only host, management prune ---
# The host (test-0, the SPIFFE "spire" role) may add to its repository but
# not destroy history: the bucket is versioned and the role can't delete
# object versions. Management (admin-0, root here; a privileged off-host job
# in production) recovers, prunes, and purges old versions.
set -e
S3=https://versitygw.versitygw:7070
RESTIC="restic --insecure-no-password -o s3.bucket-lookup=path"
host() { kubectl exec -i test-0 -c main -- bash -ec "$1"; }
mgmt() { kubectl exec -i admin-0 -c main -- bash -ec "$1"; }
expect_fail() {
	local desc="$1"
	shift
	if "$@"; then
		echo "$desc should have failed but didn't..."
		exit 1
	fi
	echo "$desc failed as expected. Moving on..."
}
count_snapshots() { "$1" "$RESTIC snapshots --json" | grep -o '"short_id"' | wc -l; }

echo "Host backs up twice..."
host 'timeout 300 bash -c "until [ -x /usr/local/bin/restic ]; do sleep 1; done"'
host "mkdir -p /tmp/backup && echo one > /tmp/backup/file1 && $RESTIC backup /tmp/backup"
host "echo two > /tmp/backup/file2 && $RESTIC backup /tmp/backup"
test "$(count_snapshots host)" -eq 2
first=$(host "$RESTIC snapshots --json" | grep -o '"short_id":"[^"]*"' | head -1 | cut -d'"' -f4)
host "$RESTIC ls $first | grep -q /tmp/backup/file1 && ! $RESTIC ls $first | grep -q /tmp/backup/file2"
host "$RESTIC ls latest | grep -q /tmp/backup/file2"

echo "Host can't destroy history..."
vid=$(host 'aws s3api head-object --bucket data --key test/restic/config --query VersionId --output text')
test -n "$vid" && test "$vid" != None
set +e
expect_fail "Host deleting an object version" host "aws s3api delete-object --bucket data --key test/restic/config --version-id $vid"
expect_fail "Host listing object versions" host 'aws s3api list-object-versions --bucket data --prefix test/restic/'
set -e
# A plain delete is allowed, but only adds a delete marker.
host 'aws s3 rm s3://data/test/restic/config'
set +e
expect_fail "Host using the repository with config deleted" host "$RESTIC snapshots"
set -e

echo "Management recovers the deleted config..."
marker=$(mgmt "aws --endpoint-url $S3 s3api list-object-versions --bucket data --prefix test/restic/config --query 'DeleteMarkers[?IsLatest].VersionId' --output text")
test -n "$marker" && test "$marker" != None
mgmt "aws --endpoint-url $S3 s3api delete-object --bucket data --key test/restic/config --version-id $marker"
mgmt "$RESTIC check"

echo "Management prunes..."
mgmt "$RESTIC forget --keep-last 1 --prune"
test "$(count_snapshots mgmt)" -eq 1

echo "Management purges old object versions..."
# Non-current versions first, then delete markers: removing a marker while
# a version is still under it would make that version current again.
mgmt "
purge() {
	while true; do
		aws --endpoint-url $S3 s3api list-object-versions --bucket data --prefix test/restic/ --output json --query \"\$1\" > /tmp/purge.json
		grep -q '\"Key\"' /tmp/purge.json || break
		aws --endpoint-url $S3 s3api delete-objects --bucket data --delete file:///tmp/purge.json
	done
}
purge '{Objects: (Versions[?IsLatest==\`false\`].{Key: Key, VersionId: VersionId})[:1000], Quiet: \`true\`}'
purge '{Objects: (DeleteMarkers[].{Key: Key, VersionId: VersionId})[:1000], Quiet: \`true\`}'
"
left=$(mgmt "aws --endpoint-url $S3 s3api list-object-versions --bucket data --prefix test/restic/ --query 'length([Versions[?IsLatest==\`false\`], DeleteMarkers][][].VersionId)' --output text")
test "$left" -eq 0

echo "Host repository still works..."
host "$RESTIC check"
host "rm -rf /tmp/restore && $RESTIC restore latest --target /tmp/restore && diff -r /tmp/backup /tmp/restore/tmp/backup"
host "echo three > /tmp/backup/file3 && $RESTIC backup /tmp/backup"
test "$(count_snapshots host)" -eq 2

echo Done. Tests passed.
