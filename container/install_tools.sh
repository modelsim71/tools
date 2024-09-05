#!/bin/bash

# packages
dnf install -y iproute iputils ethtool procps-ng wget
dnf install -y gcc vim nmap automake bzip2
dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm

if ! netperf -V >/dev/null; then
    NETPERF="http://netqe-bj.usersys.redhat.com/share/tools/netperf-20210121.tar.bz2"
    wget -nv -N $NETPERF
    tar xjvf "$(basename $NETPERF)"
    pushd "$(basename $NETPERF| awk -F. '{print $1}')" || echo "pushd error" >> "output"
    ./autogen.sh
    ./configure CFLAGS=-fcommon && make && make install
    popd || echo "pushd error" >> "output"
    netperf -V
fi

if ! which dpdk >/dev/null; then
    DPDK_RPM="http://download.devel.redhat.com/brewroot/packages/dpdk/20.11/3.el8/x86_64/dpdk-20.11-3.el8.x86_64.rpm"
    DPDK_TOOLS_RPM="$(dirname "$DPDK_RPM")/$(basename "$DPDK_RPM"| sed 's/dpdk/dpdk-tools/')"
    DRIVECTL_RPM="http://download.devel.redhat.com/brewroot/packages/driverctl/0.95/4.el8/noarch/driverctl-0.95-4.el8.noarch.rpm"

    dnf install -y "$DPDK_RPM" "$DPDK_TOOLS_RPM" "$DRIVECTL_RPM"
    which dpdk-testpmd &>/dev/null || ln -s "$(which testpmd)" /usr/bin/dpdk-testpmd
fi
