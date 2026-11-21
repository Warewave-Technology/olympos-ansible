# A systemd container standing in for the VM (Ubuntu 24.04), started by tests/run_e2e.sh:
#   docker run -d --name olympos-ans-e2e-ubuntu --privileged --cgroupns=host \
#     -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock olympos-ans-e2e-ubuntu
# What a fresh cloud image has, plus python3 (Ansible), sudo (become_user) and curl.
FROM ubuntu:24.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      systemd systemd-sysv ca-certificates curl sudo python3 \
 && rm -rf /var/lib/apt/lists/*
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
