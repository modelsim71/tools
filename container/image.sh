#!/bin/bash
QUAY=docker://quay.io/rh-ee-xudu/rhel
NFS_SERVER=netqe-bj.usersys.redhat.com:/home/share/xudu/oc_image

UPLOAD=no
ARCHIVE=no
MAINTAINER=elondu
TAG=latest
VERSION=0.1
USE_CONTAINERFILE=

# Functions
install_packages()
{
	rpm -qa | grep -q podman || dnf install -y podman
	rpm -qa | grep -q buildah || dnf install -y buildah
}

cleanup()
{
 	#podman images | grep "$NEW_IMAGE" | awk '{print $3}' | xargs -I {} bash -c "podman rm {}; podman rmi {}"
	grep -qs '/mnt/container' /proc/mounts && umount /mnt/container
}

create_container()
{
	local container
	local local_image="localhost/$NEW_IMAGE"

 	podman images | grep "$NEW_IMAGE" | awk '{print $3}' | xargs -I {} bash -c "podman rm -f {}; podman rmi -f {}"

	if [ -z "$USE_CONTAINERFILE" ]; then
		container=$(buildah from "$BASE_IMAGE")
		if [ -n "$INTALL_FILE" ]; then
			buildah copy "$container" "$INTALL_FILE" "/opt"
			buildah run "$container" -- bash -c "sh /opt/$INTALL_FILE 2>&1 | tee /var/log/install.log"
			sleep 3
		fi
		buildah config --label maintainer="$MAINTAINER" "$container"
		buildah config --label version="$VERSION" "$container"
		buildah commit "$container" "$local_image"
	else
		if [ -n "$INTALL_FILE" ]; then
			cat > Containerfile <<-EOF
				FROM "$BASE_IMAGE"
				COPY $INTALL_FILE /opt
				RUN sh /opt/$INTALL_FILE 2>&1 | tee /var/log/install.log
				LABEL maintainer="$MAINTAINER"
				LABEL version="$VERSION"
				WORKDIR /root/
				CMD ["/bin/bash"]
			EOF
		else
			cat > Containerfile <<-EOF
				FROM "$BASE_IMAGE"
				LABEL maintainer="$MAINTAINER"
				LABEL version="$VERSION"
				WORKDIR /root/
				CMD ["/bin/bash"]
			EOF
		fi
		buildah bud -t "$local_image" .
	fi

	if [[ $ARCHIVE = "yes" ]] ; then
		IMAGE_TAR_FILE=$NEW_IMAGE.tar
		echo "archive $local_image to $NFS_SERVER"
		podman save -o "$IMAGE_TAR_FILE" "$local_image"
		mkdir -p /mnt/container
		mount "$NFS_SERVER" /mnt/container
		cp "$IMAGE_TAR_FILE" /mnt/container
		ls -l /mnt/container
		umount /mnt/container
	fi

	if [[ $UPLOAD = "yes" ]] ; then
		REMOTE_IMAGE="$QUAY"/"$NEW_IMAGE":"$TAG"
		echo "uploading $local_image to $REMOTE_IMAGE"
		buildah login -u="rh-ee-xudu" -p="7U1Ik4haUvzwo+MLZUAEysElsS1q/VuuNUJUjYj7vaOmds9K8lwP5J1WYsgv9pYq" quay.io
		sleep 3
		buildah push "$local_image" "$REMOTE_IMAGE"
	fi
}

check()
{
	case "$ACTION" in
		create)
			if [ -z "$BASE_IMAGE" ]; then
				echo "Error: Base image not exist!"
				return 1
			fi

			if [ -z "$NEW_IMAGE" ]; then
				echo "Error: Don't specify new image name!"
				return 1
			fi
			;;
		*)
			echo "Error: Could not parse action $ACTION!"
			exit 1
			;;
	esac
}

actions()
{
	case "$ACTION" in
		create)
			echo "Create container based on $BASE_IMAGE"

			install_packages
			create_container
			;;
		*)
			echo "Error: Could not parse action $ACTION!"
			exit 1
			;;
	esac
}

# signal
signal_handler()
{
	cleanup
	exit 0
}
trap "signal_handler" EXIT INT TERM

usage()
{
	cat <<-EOF
	container script

	Input options:
	-b, --b                Base container image
	-i, --image            Generated container image name
	-f, --file             Install file
	-t, --tag              Generated container image tag
	-a, --archive          Archive container image
	-u, --upload           Upload container image

	Examples:
		./image.sh create -b registry.access.redhat.com/ubi9 -i rhel9
	EOF
}
progname=${0##*/}

if [ $# -lt 2 ]; then
	usage >&2
	exit 1
fi

ACTION=$1; shift

_at=$(getopt -o b:i:t:f:auh \
	--long base: \
	--long image: \
	--long file: \
	--long tag: \
	--long archive \
	--long upload \
	--long help \
	-n "$progname" -- "$@")
eval set -- "$_at"

while true; do
	case "$1" in
		-b|--base)          BASE_IMAGE=$2; shift 2;;
		-i|--image)         NEW_IMAGE="$2"; shift 2;;
		-f|--file)          INTALL_FILE=$2; shift 2;;
		-t|--tag)           TAG="$2"; shift 2;;
		-a|--archive)       ARCHIVE="yes"; shift 1;;
		-u|--upload)        UPLOAD="yes"; shift 1;;
		-h|--help)          usage >&2;exit 0;;
		--)                 shift;break;;
		*)                  echo "Error: Could not parse parameter $1!";exit 1;;
	esac
done

check

actions