# A systemd container standing in for the VM (Rocky Linux 9), started by tests/run_e2e.sh:
#   docker run -d --name olympos-ans-e2e-rocky --privileged --cgroupns=host \
#     -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock olympos-ans-e2e-rocky
# What a fresh cloud image has, plus python3 (Ansible), sudo (become_user) and curl.
FROM rockylinux:9
RUN dnf -y install systemd sudo python3 ca-certificates \
 && dnf clean all \
 && rm -rf /var/cache/dnf
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
