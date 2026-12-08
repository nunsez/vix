#!/bin/sh
# Bootstraps V and Go inside the comparison container and runs the matrix.
# It is called by run-linux.sh; do not run it on the host.
set -eu

echo '== tools'
dnf install -y -q gcc unzip curl tar util-linux >/dev/null

case "$(uname -m)" in
aarch64 | arm64)
	v_asset=v_linux_arm64.zip
	go_arch=arm64
	;;
x86_64 | amd64)
	v_asset=v_linux.zip
	go_arch=amd64
	;;
*)
	echo "unsupported architecture: $(uname -m)" >&2
	exit 1
	;;
esac

echo '== V and Go'
cd /opt
curl -fsSL -o v.zip "https://github.com/vlang/v/releases/download/0.5.3/${v_asset}"
unzip -q -o v.zip
curl -fsSL -o go.tgz "https://go.dev/dl/go1.27.4.linux-${go_arch}.tar.gz"
tar -C /usr/local -xzf go.tgz
export PATH="/opt/v:/usr/local/go/bin:$PATH"
v version
go version

echo '== matrix'
cd /src/benchmarks/compare
exec ./run.sh
