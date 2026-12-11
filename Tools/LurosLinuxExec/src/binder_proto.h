#ifndef LUROS_BINDER_PROTO_H
#define LUROS_BINDER_PROTO_H

#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define L_IOC(dir, type, nr, size) (((uint32_t)(dir) << 30) | ((uint32_t)(size) << 16) | ((uint32_t)(type) << 8) | (uint32_t)(nr))
#define L_IO(type, nr) L_IOC(0u, (type), (nr), 0u)
#define L_IOW(type, nr, size) L_IOC(1u, (type), (nr), (size))
#define L_IOR(type, nr, size) L_IOC(2u, (type), (nr), (size))
#define L_IOWR(type, nr, size) L_IOC(3u, (type), (nr), (size))
#define L_BINDER_CURRENT_PROTOCOL_VERSION 8
#define L_BINDER_TYPE_BINDER 0x73622a85u
#define L_BINDER_TYPE_WEAK_BINDER 0x77622a85u
#define L_BINDER_TYPE_HANDLE 0x73682a85u
#define L_BINDER_TYPE_WEAK_HANDLE 0x77682a85u
#define L_BINDER_TYPE_FD 0x66642a85u
#define L_TF_ONE_WAY 0x01u
#define L_TF_ROOT_OBJECT 0x04u
#define L_TF_STATUS_CODE 0x08u
#define L_TF_ACCEPT_FDS 0x10u
struct l_binder_object_header { uint32_t type; };
struct l_flat_binder_object { struct l_binder_object_header hdr; uint32_t flags; union { uint64_t binder; uint32_t handle; }; uint64_t cookie; };
_Static_assert(sizeof(struct l_flat_binder_object) == 24, "flat_binder_object 24B");
struct l_binder_fd_object { struct l_binder_object_header hdr; uint32_t pad_flags; union { uint64_t pad_binder; uint32_t fd; }; uint64_t cookie; };
_Static_assert(sizeof(struct l_binder_fd_object) == 24, "binder_fd_object 24B");
struct l_binder_write_read { uint64_t write_size; uint64_t write_consumed; uint64_t write_buffer; uint64_t read_size; uint64_t read_consumed; uint64_t read_buffer; };
_Static_assert(sizeof(struct l_binder_write_read) == 48, "binder_write_read 48B");
struct l_binder_version { int32_t protocol_version; };
_Static_assert(sizeof(struct l_binder_version) == 4, "binder_version 4B");
struct l_binder_transaction_data { union { uint32_t handle; uint64_t ptr; } target; uint64_t cookie; uint32_t code; uint32_t flags; int32_t sender_pid; uint32_t sender_euid; uint64_t data_size; uint64_t offsets_size; union { struct { uint64_t buffer; uint64_t offsets; } ptr; uint8_t buf[8]; } data; };
_Static_assert(sizeof(struct l_binder_transaction_data) == 64, "binder_transaction_data 64B");
struct l_binder_ptr_cookie { uint64_t ptr; uint64_t cookie; };
#define L_BINDER_WRITE_READ L_IOWR('b', 1, sizeof(struct l_binder_write_read))
#define L_BINDER_SET_IDLE_TIMEOUT L_IOW('b', 3, 8)
#define L_BINDER_SET_MAX_THREADS L_IOW('b', 5, 4)
#define L_BINDER_SET_IDLE_PRIORITY L_IOW('b', 6, 4)
#define L_BINDER_SET_CONTEXT_MGR L_IOW('b', 7, 4)
#define L_BINDER_THREAD_EXIT L_IOW('b', 8, 4)
#define L_BINDER_VERSION L_IOWR('b', 9, sizeof(struct l_binder_version))
#define L_BINDER_SET_CONTEXT_MGR_EXT L_IOW('b', 13, sizeof(struct l_flat_binder_object))
#define L_BR_ERROR L_IOR('r', 0, 4)
#define L_BR_OK L_IO('r', 1)
#define L_BR_TRANSACTION L_IOR('r', 2, sizeof(struct l_binder_transaction_data))
#define L_BR_REPLY L_IOR('r', 3, sizeof(struct l_binder_transaction_data))
#define L_BR_DEAD_REPLY L_IO('r', 5)
#define L_BR_TRANSACTION_COMPLETE L_IO('r', 6)
#define L_BR_NOOP L_IO('r', 12)
#define L_BR_FINISHED L_IO('r', 14)
#define L_BC_TRANSACTION L_IOW('c', 0, sizeof(struct l_binder_transaction_data))
#define L_BC_REPLY L_IOW('c', 1, sizeof(struct l_binder_transaction_data))
#define L_BC_FREE_BUFFER L_IOW('c', 3, 8)
#define L_BC_INCREFS L_IOW('c', 4, 4)
#define L_BC_ACQUIRE L_IOW('c', 5, 4)
#define L_BC_RELEASE L_IOW('c', 6, 4)
#define L_BC_DECREFS L_IOW('c', 7, 4)
#define L_BC_INCREFS_DONE L_IOW('c', 8, sizeof(struct l_binder_ptr_cookie))
#define L_BC_ACQUIRE_DONE L_IOW('c', 9, sizeof(struct l_binder_ptr_cookie))
#define L_BC_REGISTER_LOOPER L_IO('c', 11)
#define L_BC_ENTER_LOOPER L_IO('c', 12)
#define L_BC_EXIT_LOOPER L_IO('c', 13)
#define BINDER_WIRE_MAX_FDS 16
#define BINDER_WIRE_MAX_PAYLOAD (512 * 1024)
enum BinderWireMsgType { BMSG_HELLO = 1, BMSG_SET_CONTEXT_MGR = 2, BMSG_OK = 3, BMSG_ERR = 4, BMSG_TXN = 5, BMSG_REPLY = 6, BMSG_DELIVER_TXN = 7, BMSG_DELIVER_REPLY = 8, BMSG_TXN_COMPLETE = 9, BMSG_DEAD_REPLY = 10 };
typedef struct { uint32_t type; uint32_t target_handle; uint64_t target_ptr; uint64_t cookie; uint32_t code; uint32_t flags; int32_t sender_pid; uint32_t sender_euid; uint32_t data_size; uint32_t offsets_size; uint32_t fd_count; uint32_t reserved; } BinderWireHdr;
_Static_assert(sizeof(BinderWireHdr) == 56, "BinderWireHdr 56B");
static inline int binder_wire_read_exact(int fd, void *buf, size_t len) { size_t off=0; while (off<len) { ssize_t n=recv(fd,(uint8_t*)buf+off,len-off,0); if(n<0){if(errno==EINTR)continue;return -1;} if(n==0){errno=ECONNRESET;return -1;} off+=(size_t)n;} return 0; }
static inline int binder_wire_send(int fd,const BinderWireHdr *hdr,const void *data,const void *offsets,const int *pass_fds,uint32_t fd_count) { struct iovec iov[3]; int iovcnt=0; iov[iovcnt]=(struct iovec){(void*)hdr,sizeof(*hdr)}; iovcnt++; if(hdr->data_size>0&&data){iov[iovcnt]=(struct iovec){(void*)data,hdr->data_size};iovcnt++;} if(hdr->offsets_size>0&&offsets){iov[iovcnt]=(struct iovec){(void*)offsets,hdr->offsets_size};iovcnt++;} uint8_t cbuf[CMSG_SPACE(sizeof(int)*BINDER_WIRE_MAX_FDS)]; struct msghdr msg; memset(&msg,0,sizeof(msg)); msg.msg_iov=iov;msg.msg_iovlen=iovcnt; if(fd_count>0&&pass_fds){if(fd_count>BINDER_WIRE_MAX_FDS)return -1; memset(cbuf,0,sizeof(cbuf));msg.msg_control=cbuf;msg.msg_controllen=(socklen_t)CMSG_SPACE((size_t)fd_count*sizeof(int));struct cmsghdr *cm=CMSG_FIRSTHDR(&msg);cm->cmsg_level=SOL_SOCKET;cm->cmsg_type=SCM_RIGHTS;cm->cmsg_len=(socklen_t)CMSG_LEN((size_t)fd_count*sizeof(int));memcpy(CMSG_DATA(cm),pass_fds,(size_t)fd_count*sizeof(int));} while(1){ssize_t n=sendmsg(fd,&msg,0);if(n<0){if(errno==EINTR)continue;return -1;} size_t total=sizeof(*hdr)+hdr->data_size+hdr->offsets_size;if((size_t)n<total){size_t sent=(size_t)n;for(int k=0;k<iovcnt;k++){if(sent>=iov[k].iov_len){sent-=iov[k].iov_len;continue;}const uint8_t*p=(const uint8_t*)iov[k].iov_base+sent;size_t rem=iov[k].iov_len-sent;sent=0;while(rem>0){ssize_t m=send(fd,p,rem,0);if(m<0){if(errno==EINTR)continue;return -1;}p+=m;rem-=(size_t)m;}}}return 0;} }
static inline int binder_wire_recv(int fd,BinderWireHdr *hdr,uint8_t *payload_buf,size_t payload_cap,int *out_fds,uint32_t *out_fd_count){if(out_fd_count)*out_fd_count=0;uint8_t cbuf[CMSG_SPACE(sizeof(int)*BINDER_WIRE_MAX_FDS)];struct iovec iov={.iov_base=hdr,.iov_len=sizeof(*hdr)};struct msghdr msg;memset(&msg,0,sizeof(msg));msg.msg_iov=&iov;msg.msg_iovlen=1;msg.msg_control=cbuf;msg.msg_controllen=sizeof(cbuf);ssize_t first;while(1){first=recvmsg(fd,&msg,0);if(first<0){if(errno==EINTR)continue;return -1;}if(first==0){errno=ECONNRESET;return -1;}break;}if((size_t)first<sizeof(*hdr)&&binder_wire_read_exact(fd,(uint8_t*)hdr+first,sizeof(*hdr)-(size_t)first)<0)return -1;if(out_fds&&out_fd_count)for(struct cmsghdr*cm=CMSG_FIRSTHDR(&msg);cm;cm=CMSG_NXTHDR(&msg,cm))if(cm->cmsg_level==SOL_SOCKET&&cm->cmsg_type==SCM_RIGHTS){size_t dbytes=(size_t)cm->cmsg_len-CMSG_LEN(0);uint32_t cnt=(uint32_t)(dbytes/sizeof(int));if(cnt>BINDER_WIRE_MAX_FDS)cnt=BINDER_WIRE_MAX_FDS;memcpy(out_fds,CMSG_DATA(cm),(size_t)cnt*sizeof(int));*out_fd_count=cnt;}size_t total=(size_t)hdr->data_size+(size_t)hdr->offsets_size;if(total>payload_cap){errno=EMSGSIZE;return -1;}return total>0?binder_wire_read_exact(fd,payload_buf,total):0;}
static inline void binder_fill_sockaddr(const char *path,struct sockaddr_un *out_sun){memset(out_sun,0,sizeof(*out_sun));out_sun->sun_family=AF_UNIX;if(strlen(path)<sizeof(out_sun->sun_path))snprintf(out_sun->sun_path,sizeof(out_sun->sun_path),"%s",path);else{uint64_t h=14695981039346656037ULL;for(const unsigned char*p=(const unsigned char*)path;*p;p++){h^=(uint64_t)(*p);h*=1099511628211ULL;}snprintf(out_sun->sun_path,sizeof(out_sun->sun_path),"/tmp/lb-%016llx.sock",(unsigned long long)h);}out_sun->sun_len=(uint8_t)(offsetof(struct sockaddr_un,sun_path)+strlen(out_sun->sun_path)+1);}
#endif
