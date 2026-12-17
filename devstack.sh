#!/bin/bash
#
# Install devstack as openstack test environment within an incus VM with nested virtualization.
#
# TODO:
# - create LVM volume group: stack-volumes (VOLUME_GROUP_NAME)
#   - logical volumes in VOLUME_GROUP_NAME beginning with VOLUME_NAME_PREFIX are deleted
#   - pvcreate /dev/sdc; vgcreate stack-volumes /dev/sdc
# - https://kubevirt.io/quickstart_cloud/
#   - https://github.com/kubevirt/kubevirt
# - Einstellungen: Zeitzone besser setzen: Deutschland (Berlin)
# - DNS-Server richtig setzen, auch dann Netzwerksetup nochmal anschauen.
# - IPv6 Review. Warum ist -4 notwendig auf devstack?
# - Muss man auf jeden Fall ovs-vsctl vor der Installation aufrufen?
# - Funktioniert alles auch noch nach einem Reboot?
# - Noch mehr images hinzufügen: Ubuntu 26.04, RHEL, Debian-Incus-Image.
# - Devstack auf einem stable-Branch (2026.2) testen.
# - Weitere Region/Compute hinzufügen.
# - Swift einschalten
# - Ceph konfigurieren?
# - Possible performance tweaks:
#   - virtual networking: hw_vif_multiqueue_enabled=true,
#     use "ethtool -L $device combined 2" with number of vCPUs
#   - nova.conf: [libvirt] disk_cachemodes="file=none,block=none"
#   - glance: hw_disk_discard=unmap
#   - guest system: /sys/block/vda/queue/scheduler: none (ok for debian-13)
#

# What version of Debian to test?
#DEBIAN_VERSION=12   # Has bad incus(?)/etc/resolv.conf for me.
DEBIAN_VERSION=13
#DEBIAN_VERSION=forky

# incus server where a new VM is launched to test devstack:
INCUS_SERVER=srv

# name of the VM where devstack is installed:
DEVSTACK_SERVER=devstack
# MAC hardware address of the devstack VM:
DEVSTACK_HWADDR=10:66:6a:27:4e:3f
# RAM/CPU/MAC for the devstack VM:
ICONFIG="-c limits.memory=12GB -c limits.cpu=6 -c volatile.eth0.hwaddr=$DEVSTACK_HWADDR"

# Should a devstack branch be tested?
#DEVSTACK_BRANCH="-b stable/2026.2"

WGETOPTS="-4 -nc"

# Wait for incus instance to start function
wait_for_processes()
{
  local instance="$1"
  echo "Waiting for agent to start in $instance..."
  while true ; do
    local processes
    processes=$(incus query /1.0/instances/$instance/state | jq '.processes')
    #processes="$(incus query "/1.0/instances/$instance/state?filter=&project=your-project-name" | jq '.processes')"
    if test $processes -gt 0 ; then
      echo "Agent is running for instance '$instance'."
      break
    fi
    sleep 1
  done
}

# Wait for incus cloud-init to finish
wait_for_cloud_init()
{
  local instance="$1"
  local rc=0
  incus exec "$instance" -- cloud-init status --wait || rc="$?"
  if test "$rc" -ne 0 -a "$rc" -ne 2 ; then
    echo "*** cloud-init failed ($rc) ***"
    exit 1
  fi
}

# If we run on our incus server, then create a new virtual machine
# as devstack server.
if test "X$UID" = "X0" -a "$HOSTNAME" = "$INCUS_SERVER" ; then
  echo "Starting a devstack vm on an incus server."
  host=$DEVSTACK_SERVER
  if ! test -d /var/lib/incus/storage-pools/default/virtual-machines/$host ; then
    incus launch images:debian/$DEBIAN_VERSION/cloud $host --vm -p vm $ICONFIG
    #sleep 50
    #incus wait $host agent
    wait_for_processes $host
    wait_for_cloud_init $host
  fi
  incus file push /root/setup.sh $host/root/
  incus file push /devstack.sh /devstack.patch $host/
  incus exec $host /root/setup.sh
  incus exec $host /devstack.sh
  incus stop $host
  incus start $host
  exit 0
  # How to (manually) stop/delete the incus VM for cleanup:
  #incus stop devstack --force
  #incus delete devstack
fi

# Configure the devstack server before starting the stack.sh install.
if test "X$UID" = "X0" -a "$HOSTNAME" = "$DEVSTACK_SERVER" ; then
  echo "Configuration on devstack server."

  # XXX debian-12 has bad /etc/resolv.conf here.

  apt="apt-get -qq -y"
  $apt install git patch uuid-runtime atop ifupdown openvswitch-switch
  # Running as root, so just right after OS installation.
  if ! test -d /opt/stack ; then
    useradd -s /bin/bash -d /opt/stack -m stack
  fi
  chmod +x /opt/stack
  adduser stack sudo
  echo "stack ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/stack
  chmod 0440 /etc/sudoers.d/stack
  if ! test -d /opt/stack/.ssh ; then
    su stack -c "mkdir -m 0700 -p ~/.ssh"
  fi
  if test -s /root/.ssh/authorized_keys && ! test -s /opt/stack/.ssh/authorized_keys ; then
    cp /root/.ssh/authorized_keys /opt/stack/.ssh/authorized_keys
    chown stack:stack /opt/stack/.ssh/authorized_keys
  fi
  if ! test -f /opt/stack/devstack.sh ; then
    cp /devstack.sh /opt/stack/devstack.sh
    chown stack:stack /opt/stack/devstack.sh
  fi
  #echo 'ACTION=="add", SUBSYSTEM=="net", KERNEL=="br-ex", RUN+="/usr/sbin/ethtool -K br-ex tx off"' > /etc/udev/rules.d/99-disable-ovs-offload.rules
  ovs-vsctl --may-exist add-br br-ex
  ovs-vsctl --may-exist add-port br-ex enp5s0
  cat > /etc/network/interfaces <<-EOM
	source /etc/network/interfaces.d/*

	auto lo
	iface lo inet loopback

	# Physical interface attached to br-ex (no IP here)
	allow-ovs br-ex
	auto enp5s0
	allow-hotplug enp5s0
	iface enp5s0 inet manual
	    #ovs_bridge br-ex
	    #ovs_type OVSPort
	    #offload-tx off
	    #pre-up sysctl -w net.ipv6.conf.\$IFACE.disable_ipv6=1
	    pre-up ip link set dev \$IFACE up
	    post-down ip link set dev \$IFACE down

	# OVS Bridge with static IP
	auto br-ex
	allow-hotplug br-ex
	iface br-ex inet static
	    #ovs_type OVSBridge
	    #ovs_ports enp5s0
	    address 192.168.123.103/24
	    gateway 192.168.123.254
	    dns-nameservers 192.168.123.254
EOM
  mkdir -p /etc/systemd/system/networking.service.d
  cat > /etc/systemd/system/networking.service.d/ovs.conf <<-EOM
	[Unit]
	After=openvswitch-switch.service
	Wants=openvswitch-switch.service
EOM
  systemctl disable --now systemd-networkd systemd-networkd.socket
  #systemctl stop systemd-networkd.socket
  #systemctl stop systemd-networkd
  systemctl enable networking
  #systemctl restart networking
  #systemctl daemon-reload
  exit 0
fi

# Should not run as root on any other machine.
test "X$UID" = "X0" && exit 0

# Tight restrictions on where/how to start this script.
if test "$USER" != stack -o "$HOSTNAME" != "$DEVSTACK_SERVER" -o "$PWD" != /opt/stack ; then
  exit 1
fi

if ! test -d devstack ; then
  #git clone $DEVSTACK_BRANCH https://opendev.org/openstack/devstack
  git clone $DEVSTACK_BRANCH https://github.com/openstack/devstack
  pushd devstack
    patch -s -p1 < /devstack.patch
  popd
fi

pushd devstack
  if ! test -f local.conf ; then
    cat > local.conf <<-'EOM'
	[[local|localrc]]

	# password for admin and demo users:
	ADMIN_PASSWORD=nomoresecret

	# internal passwords:
	DATABASE_PASSWORD=stackdb
	RABBIT_PASSWORD=stackqueue
	SERVICE_PASSWORD=stackservice

	# More performance for guest VMs:
	LIBVIRT_CPU_MODE="host-model"

	#REGION_NAME=RegionOne

	# To install a second region:
	#disable_service horizon
	#REGION_NAME=RegionTwo
	#KEYSTONE_SERVICE_HOST=192.168.123.103
	#KEYSTONE_REGION_NAME=RegionOne

	# https://docs.openstack.org/devstack/2026.2/guides/neutron.html
	# Test network setup with one nic: https://github.com/openstack/devstack/blob/master/doc/source/guides/neutron.rst
	# ML2/OVS (standard in newer DevStack releases), older use OVN

	HOST_IP=192.168.123.103
	#HOST_IPV6=2001:db8::7
	FLOATING_RANGE="192.168.123.0/24"
	Q_FLOATING_ALLOCATION_POOL="start=192.168.123.225,end=192.168.123.238"
	PUBLIC_NETWORK_GATEWAY=192.168.123.254
	Q_ASSIGN_GATEWAY_TO_PUBLIC_BRIDGE=False

	# OVN / Neutron Konfiguration für externe Bridge
	Q_USE_PROVIDERNET_FOR_PUBLIC=True
	OVS_PHYSICAL_BRIDGE=br-ex
	PUBLIC_BRIDGE=br-ex
	OVS_BRIDGE_MAPPINGS=public:br-ex

	# Internal IP address space:
	#FIXED_RANGE=10.11.12.0/24
	#IPV4_ADDRS_SAFE_TO_USE="10.11.12.0/24"

	# If you have 2 or more interfaces on your devstack server, you can allocate an interface to neutron to fully manage.
	# This should not be the same interface you use to ssh into the devstack server itself.
	#PUBLIC_INTERFACE=eth1
	# That will put all layer 2 traffic from your guests onto the main network. When running in this mode the ip masq rule
	# is not added in your devstack, you are responsible for making routing work on your local network.

	# To install further compute nodes:
	# My own IP of this server:
	#HOST_IP=192.168.123.12
	#SERVICE_HOST=192.168.123.11
	#MYSQL_HOST=$SERVICE_HOST
	#RABBIT_HOST=$SERVICE_HOST
	#GLANCE_HOSTPORT=$SERVICE_HOST:9292
	#DATABASE_TYPE=mysql
	#ENABLED_SERVICES=n-cpu,c-vol,placement-client,ovn-controller,ovs-vswitchd,ovsdb-server,q-ovn-metadata-agent
	#NOVA_VNC_ENABLED=True
	#NOVNCPROXY_URL="http://$SERVICE_HOST:6080/vnc_lite.html"
	#VNCSERVER_LISTEN=$HOST_IP
	#VNCSERVER_PROXYCLIENT_ADDRESS=$VNCSERVER_LISTEN
	# Verify this server shows up in: "nova service-list --binary nova-compute" and then run
	# "./tools/discover_hosts.sh" to map compute host to the single cell.

	LOGFILE=$DEST/logs/stack.sh.log
	LOGDAYS=28

	GLANCE_LIMIT_IMAGE_SIZE_TOTAL=5000
	# Runtime command:
	#openstack --os-cloud devstack-system-admin registered limit set \
	#  --service glance --default-limit 5000 --region RegionOne image_size_total

	#SWIFT_USE_MOD_WSGI=True

	#VOLUME_GROUP_NAME="stack-volumes"
	#VOLUME_NAME_PREFIX="volume-"
	#VOLUME_BACKING_FILE_SIZE=30G
	# pvcreate /dev/sdx
	# vgcreate stack-volumes /dev/sdx

	#PIP_UPGRADE=True
	INSTALL_TEMPEST=False
	#INSTALL_TEMPEST=True
	#DOWNLOAD_DEFAULT_IMAGES=False
	#IMAGE_URLS=
	#DEFAULT_INSTANCE_TYPE=m1.tiny

	#enable_service s-proxy s-object s-container s-account
	#SWIFT_HASH=96a3d6b56c1f479c8b4e70ab5c2000f5
	#SWIFT_HASH=$(echo $RANDOM | md5sum | head -c 32)
	#SWIFT_HASH=$(echo $RANDOM | md5sum | head -c 30; echo;)
	#SWIFT_REPLICAS=1
	# The data for Swift is stored by default in (``$DEST/data/swift``),
	# or (``$DATA_DIR/swift``) if ``DATA_DIR`` has been set, and can be
	# moved by setting ``SWIFT_DATA_DIR``. The directory will be created
	# if it does not exist.
	#SWIFT_DATA_DIR=$DEST/data
	SWIFT_LOOPBACK_DISK_SIZE=6G
	SWIFT_MAX_FILE_SIZE=5368709122

	#enable_service s3api
EOM
  fi

  cat > cloud-init.sh <<-EOM
	#!/bin/bash

	useradd --groups sudo --create-home --shell /bin/bash test
	echo test:test | chpasswd

	if test -d /home/debian ; then
	  echo debian:debian | chpasswd
	fi
	if test -d /home/ubuntu ; then
	  echo ubuntu:ubuntu | chpasswd
	fi

	sed -i -e 's/^nameserver .*/nameserver 192.168.123.254/' /etc/resolv.conf
	sed -i -e 's/^hosts:.*/hosts: files dns/' /etc/nsswitch.conf
EOM

  #./stack.sh

  #./tools/info.sh

  #. openrc admin admin

  #glance image-list
  #openstack image list
  #openstack image show debian-13
  #openstack project list
  #openstack user list
  #openstack role assignment list

  #openstack network agent list
  #openstack router list
  #openstack router show router1
  #openstack subnet list
  #openstack subnet show public-subnet

  #openstack project create testproject
  #openstack user create laroche --password=nomoresecret --project testproject
  #openstack role add Member --user laroche --project testproject
  #openstack role assignment list

  #openstack server list

if test "X$1" = Ximages ; then
  . openrc admin admin
  #. openrc demo demo

  # --config-drive true --use-config-drive --auto-network --security-group default
  #openstack image set --property os_secure_boot=disabled <IMAGE_ID_ODER_NAME>
  #openstack image set --property os_secure_boot=required <IMAGE_ID_ODER_NAME>

  DEFAULT="--public --property hw_firmware_type=uefi --property hw_machine_type=q35 --min-ram 512 --min-disk 1"
  QCOW="--container-format bare --disk-format qcow2"
  DEBIAN="--property os_type=linux --property os_distro=debian --property os_admin_user=debian --property os_version=13"
  SCSI="--property hw_disk_bus=scsi --property hw_scsi_model=virtio-scsi"
  wget $WGETOPTS https://cdimage.debian.org/images/cloud/trixie/latest/debian-13-generic-amd64.qcow2
  openstack image create $DEFAULT $QCOW $DEBIAN --file debian-13-generic-amd64.qcow2 debian-13
  openstack image create $DEFAULT $QCOW $DEBIAN $SCSI --file debian-13-generic-amd64.qcow2 debian-13-scsi

  #wget $WGETOPTS http://cloud-images.ubuntu.com/releases/22.04/release/ubuntu-22.04-server-cloudimg-amd64.img
  #openstack image create Ubuntu2204 --file ubuntu-22.04-server-cloudimg-amd64.img --disk-format qcow2 --container-format bare --public
  #wget $WGETOPTS https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img # Ubuntu 22.04 LTS (Jammy Jellyfish)
  #openstack image create Ubuntu2204 --file jammy-server-cloudimg-amd64.img --disk-format qcow2 --container-format bare --public

  if false ; then
  UBUNTU24="--property os_type=linux --property os_distro=ubuntu --property os_admin_user=ubuntu --property os_version=24.04"
  wget $WGETOPTS https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img # Ubuntu 24.04 LTS (Noble Numbat)
  openstack image create $DEFAULT $QCOW $UBUNTU24 --file noble-server-cloudimg-amd64.img Ubuntu2404
  fi

  #https://cloud.centos.org/centos/9-stream/x86_64/images/
  #https://www.microsoft.com/en-us/software-download/windows10ISO
  #https://www.microsoft.com/de-de/evalcenter/evaluate-windows-10-enterprise
fi

if test "X$1" = Xserver ; then
  . openrc admin admin

  openstack flavor create --ram 512 --swap 512 --disk 5 --vcpus 2 --property hw_rng:allowed=True ds512M-2

  if ! test -f ~/.ssh/id_ed25519 ; then
    ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519 -C stack@example.com
    openstack keypair create --public-key ~/.ssh/id_ed25519.pub mykey
    #openstack keypair list
  fi

  cat > cloud-init.yaml <<-EOM
	#cloud-config
	users:
	  - default
	  - name: ubuntu
	    passwd: ubuntu
	    sudo: "ALL=(ALL) NOPASSWD:ALL"
	    home: /home/ubuntu
	    shell: /bin/bash
	    lock_passwd: false
	    gecos: Ubuntu
	  - name: devops
	    passwd: devops
            groups: sudo
            shell: /bin/bash
	    sudo: ['ALL=(ALL) NOPASSWD:ALL']
EOM

  DEFAULT="--flavor ds512M-2 --swap 512 --nic net-id=private --user-data cloud-init.sh --key-name mykey"
  # --wait --no-security-group

  openstack server create --image debian-13 $DEFAULT --description "test01 debian-13 instance" test01
  openstack floating ip create public --floating-ip-address 192.168.123.225
  openstack server add floating ip test01 192.168.123.225

  if false ; then
  openstack server create --image debian-13-scsi $DEFAULT --description "test02 debian-13-scsi instance" test02
  openstack floating ip create public --floating-ip-address 192.168.123.226
  openstack server add floating ip test02 192.168.123.226
  fi

  if false ; then
  openstack server create --image Ubuntu2404 $DEFAULT --description "test03 ubuntu-24.04 instance" test03
  openstack floating ip create public --floating-ip-address 192.168.123.227
  openstack server add floating ip test03 192.168.123.227
  fi
fi

  #. openrc admin admin
  #openstack flavor delete ds512M
  #openstack flavor delete ds1G
  #openstack flavor delete ds2G
  #openstack flavor delete ds4G
  #openstack flavor delete m1.nano
  #openstack flavor delete m1.large
  #openstack flavor delete m1.xlarge
  #openstack flavor create --id 6 --ram 1024 --disk 10 --vcpus 1 --property hw_rng:allowed=True m1.nano
  #openstack flavor create --id 6 --ram 1024 --disk 0 --vcpus 1 --property hw_rng:allowed=True m1.nano

  # Allow ssh/ping to guest systems:
  #openstack security group rule create --proto icmp --dst-port 0 default
  #openstack security group rule create --proto icmp default
  #openstack security group rule create --proto tcp --dst-port 22 default

  #openstack security group create heimnetz-zugriff --description "Erlaubt Ping und SSH aus dem Heimnetz"
  #openstack security group rule create --proto icmp --remote-ip 192.168.123.0/24 heimnetz-zugriff
  #openstack security group rule create --proto tcp --dst-port 22 --remote-ip 192.168.123.0/24 heimnetz-zugriff
  #openstack server add security group <VM-NAME-ODER-ID> heimnetz-zugriff

  # Reserve first 10 IPs from FIXED_RANGE to server usage:
  #for i in `seq 2 10`; do /opt/stack/nova/bin/nova-manage fixed reserve 10.11.12.$i; done
popd


if test -d tempest && test X$1 = Xtest ; then
  pushd tempest
    tox -e smoke
  popd
fi

exit 0
