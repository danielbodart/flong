#include <sys/socket.h>
#include <linux/vhost.h>
#include <linux/kvm.h>
#include <linux/vm_sockets.h>
#include <stdio.h>
#define P(x) printf("%-28s 0x%lx\n", #x, (unsigned long)(x))
int main(void){
P(VHOST_GET_FEATURES);P(VHOST_SET_FEATURES);P(VHOST_SET_OWNER);P(VHOST_SET_MEM_TABLE);P(VHOST_SET_VRING_NUM);
P(VHOST_SET_VRING_ADDR);P(VHOST_SET_VRING_BASE);P(VHOST_SET_VRING_KICK);P(VHOST_SET_VRING_CALL);
P(VHOST_VSOCK_SET_GUEST_CID);P(VHOST_VSOCK_SET_RUNNING);P(sizeof(struct vhost_vring_addr));P(sizeof(struct kvm_irqfd));P(sizeof(struct kvm_ioeventfd));
P(sizeof(struct sockaddr_vm));P(AF_VSOCK);
}
