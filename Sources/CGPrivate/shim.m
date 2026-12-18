#import "CGPrivate.h"
#import <net/if.h>
#import <net/if_media.h>
#import <string.h>
#import <sys/ioctl.h>
#import <sys/socket.h>
#import <unistd.h>

int SLInterfaceMediaActive(const char *ifname) {
    if (ifname == NULL || ifname[0] == '\0') {
        return -1;
    }
    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) {
        return -1;
    }
    struct ifmediareq ifmr;
    memset(&ifmr, 0, sizeof(ifmr));
    strlcpy(ifmr.ifm_name, ifname, sizeof(ifmr.ifm_name));
    int rc = ioctl(sock, SIOCGIFMEDIA, &ifmr);
    close(sock);
    if (rc != 0 || (ifmr.ifm_status & IFM_AVALID) == 0) {
        return -1;
    }
    return (ifmr.ifm_status & IFM_ACTIVE) != 0 ? 1 : 0;
}
