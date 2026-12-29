// Restricted rtnetlink client for Android ip applets which cannot write wide
// table IDs. Never behave like a general ip utility: only the exact per-LAN
// IPv4 selectors used by wgksu may be added or deleted.
#define _POSIX_C_SOURCE 200809L
#include <arpa/inet.h>
#include <errno.h>
#include <limits.h>
#include <linux/fib_rules.h>
#include <linux/rtnetlink.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int invalid(void) { errno = EINVAL; return -1; }
static bool number(const char *p, uint32_t *out) {
    uint32_t n = 0;
    if (!*p) return false;
    for (; *p; ++p) {
        if (*p < '0' || *p > '9') return false;
        unsigned d = (unsigned)(*p - '0');
        if (n > (UINT32_MAX - d) / 10) return false;
        n = n * 10 + d;
    }
    *out = n;
    return true;
}

static bool masked(const uint8_t *a, uint32_t bits) {
    if (!bits || bits > 32) return false;
    for (uint32_t i = bits; i < 32; ++i) {
        if (a[i / 8] & (0x80 >> (i % 8))) return false;
    }
    return true;
}

static bool subnet(const char *src, uint8_t addr[4], uint8_t *length) {
    char text[INET_ADDRSTRLEN + 5];
    if (strlen(src) >= sizeof(text)) return false;
    strcpy(text, src);
    char *slash = strchr(text, '/');
    uint32_t bits = 32;
    if (slash) {
        *slash++ = 0;
        if (!number(slash, &bits)) return false;
    }
    if (inet_pton(AF_INET, text, addr) != 1 || !masked(addr, bits)) return false;
    if (!addr[0] || addr[0] == 127 || addr[0] >= 224 ||
        (addr[0] == 169 && addr[1] == 254)) return false;
    *length = (uint8_t)bits;
    return true;
}

struct req {
    struct nlmsghdr n;
    struct fib_rule_hdr rule;
    unsigned char attrs[128];
};
_Static_assert(sizeof(struct fib_rule_hdr) == 12, "unexpected Linux fib_rule_hdr ABI");

static void putattr(struct req *q, uint16_t type, const void *data, size_t size) {
    // All callers use at most three attributes, with 4-byte values.
    size_t off = NLMSG_ALIGN(q->n.nlmsg_len);
    struct rtattr *a = (struct rtattr *)((char *)q + off);
    a->rta_type = type;
    a->rta_len = RTA_LENGTH(size);
    memcpy(RTA_DATA(a), data, size);
    q->n.nlmsg_len = off + RTA_ALIGN(a->rta_len);
}

// args starts at the literal "-4".
static int make_request(int argc, char **args, struct req *q) {
    if (argc < 3 || strcmp(args[0], "-4") || strcmp(args[1], "rule")) return invalid();
    memset(q, 0, sizeof(*q));
    q->n.nlmsg_len = NLMSG_LENGTH(sizeof(q->rule));
    q->n.nlmsg_seq = 1;
    q->n.nlmsg_flags = NLM_F_REQUEST;
    q->rule.family = AF_INET;
    if (argc == 3 && !strcmp(args[2], "show")) {
        q->n.nlmsg_type = RTM_GETRULE;
        q->n.nlmsg_flags |= NLM_F_DUMP;
        return 0;
    }
    if (argc != 9 || strcmp(args[3], "pref") || strcmp(args[4], "0") ||
        strcmp(args[5], "to") || strcmp(args[7], "lookup"))
        return invalid();
    uint32_t table, prio = 0;
    if (!number(args[8], &table) || table <= 255) return invalid();
    bool add = !strcmp(args[2], "add");
    if (!add && strcmp(args[2], "del")) return invalid();
    q->n.nlmsg_type = add ? RTM_NEWRULE : RTM_DELRULE;
    q->n.nlmsg_flags |= NLM_F_ACK | (add ? NLM_F_CREATE | NLM_F_EXCL : 0);
    q->rule.action = FR_ACT_TO_TBL;
    putattr(q, FRA_TABLE, &table, sizeof(table));
    putattr(q, FRA_PRIORITY, &prio, sizeof(prio));
    uint8_t addr[4] = {0};
    if (!subnet(args[6], addr, &q->rule.dst_len)) return invalid();
    putattr(q, FRA_DST, addr, sizeof(addr));
    return 0;
}

static uint32_t word(const void *p) { uint32_t n; memcpy(&n, p, sizeof(n)); return n; }

// Do not render another program's mark, UID, source, inversion, etc. as one
// of our exact selectors. That might authorize deletion of an unrelated rule.
static int format_rule(char *out, size_t cap, const struct nlmsghdr *n) {
    if (n->nlmsg_len < NLMSG_LENGTH(sizeof(struct fib_rule_hdr))) return invalid();
    const struct fib_rule_hdr *h = NLMSG_DATA(n);
    if (h->family != AF_INET) return invalid();
    int remain = NLMSG_PAYLOAD(n, sizeof(*h));
    const struct rtattr *a = (const void *)((const char *)h + NLMSG_ALIGN(sizeof(*h)));
    uint32_t table = h->table, pref = 0;
    const uint8_t *dst = NULL;
    bool foreign = h->src_len || h->tos || h->action != FR_ACT_TO_TBL || h->flags;
    uint32_t seen = 0;
    for (; RTA_OK(a, remain); a = RTA_NEXT(a, remain)) {
        if (a->rta_type < 32) {
            uint32_t mask = UINT32_C(1) << a->rta_type;
            if (seen & mask) return invalid();
            seen |= mask;
        }
        const void *v = RTA_DATA(a);
        size_t len = RTA_PAYLOAD(a);
        switch (a->rta_type) {
        case FRA_TABLE: case FRA_PRIORITY:
            if (len != 4) return invalid();
            if (a->rta_type == FRA_TABLE) table = word(v); else pref = word(v);
            break;
        case FRA_DST:
            if (len != 4) foreign = true; else dst = v;
            break;
        case FRA_PAD: case FRA_PROTOCOL: break; // metadata, not match conditions
        case FRA_SUPPRESS_IFGROUP: case FRA_SUPPRESS_PREFIXLEN:
            if (len != 4 || word(v) != UINT32_MAX) foreign = true;
            break;
        default: foreign = true;
        }
    }
    if (remain) return invalid();
    if (!foreign && dst && masked(dst, h->dst_len)) {
        char ip[INET_ADDRSTRLEN];
        if (!inet_ntop(AF_INET, dst, ip, sizeof(ip))) return -1;
        return snprintf(out, cap, "%u: from all to %s/%u lookup %u", pref, ip, h->dst_len, table);
    }
    return snprintf(out, cap, "%u: foreign lookup %u", pref, table);
}

static long long milliseconds(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) return -1;
    return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static int exchange(int fd, const struct req *q) {
    struct sockaddr_nl kernel = { .nl_family = AF_NETLINK };
    if (bind(fd, (struct sockaddr *)&kernel, sizeof(kernel)) < 0 ||
        sendto(fd, q, q->n.nlmsg_len, 0, (struct sockaddr *)&kernel, sizeof(kernel)) < 0)
        return -1;
    long long start = milliseconds();
    if (start < 0) return -1;
    for (;;) {
        long long now = milliseconds();
        if (now < 0) return -1;
        if (now - start >= 3000) { errno = ETIMEDOUT; return -1; }
        int left = 3000 - (int)(now - start);
        struct pollfd p = { .fd = fd, .events = POLLIN };
        int r = poll(&p, 1, left);
        if (r < 0) { if (errno == EINTR) continue; return -1; }
        if (!r) { errno = ETIMEDOUT; return -1; }
        union { struct nlmsghdr align; unsigned char data[65536]; } buf;
        struct sockaddr_nl from = {0};
        struct iovec io = { .iov_base = buf.data, .iov_len = sizeof(buf.data) };
        struct msghdr msg = { .msg_name = &from, .msg_namelen = sizeof(from), .msg_iov = &io, .msg_iovlen = 1 };
        ssize_t len = recvmsg(fd, &msg, MSG_DONTWAIT);
        if (len < 0) { if (errno == EINTR || errno == EAGAIN) continue; return -1; }
        if (!len || msg.msg_flags & MSG_TRUNC || msg.msg_namelen < sizeof(from)) return invalid();
        if (from.nl_family != AF_NETLINK || from.nl_pid) continue;
        int rem = (int)len;
        for (struct nlmsghdr *n = &buf.align; rem >= (int)NLMSG_HDRLEN && NLMSG_OK(n, (unsigned)rem);
             n = NLMSG_NEXT(n, rem)) {
            if (n->nlmsg_seq != q->n.nlmsg_seq) continue;
            if (n->nlmsg_flags & NLM_F_DUMP_INTR) { errno = EINTR; return -1; }
            bool dump = q->n.nlmsg_type == RTM_GETRULE;
            switch (n->nlmsg_type) {
            case NLMSG_NOOP: break;
            case NLMSG_DONE: case NLMSG_ERROR: {
                int error = 0;
                int sz = NLMSG_PAYLOAD(n, 0);
                if (sz >= 4) memcpy(&error, NLMSG_DATA(n), 4);
                else if (sz || n->nlmsg_type == NLMSG_ERROR) return invalid();
                if (error < 0 && error != INT_MIN) { errno = -error; return -1; }
                if (error || (dump != (n->nlmsg_type == NLMSG_DONE))) return invalid();
                return 0;
            }
            default: {
                if (!dump || n->nlmsg_type != RTM_NEWRULE) return invalid();
                char line[160];
                int count = format_rule(line, sizeof(line), n);
                if (count < 0 || (size_t)count >= sizeof(line) || puts(line) == EOF) return -1;
            }
            }
        }
        if (rem) return invalid();
    }
}

#ifndef POLICY_TEST
int main(int argc, char **argv) {
    if (argc < 3 || strcmp(argv[1], "policy")) goto bad;
    if (argc == 3 && !strcmp(argv[2], "version"))
        return puts("wgksu-policy-1") == EOF;
    struct req q;
    if (make_request(argc - 2, argv + 2, &q) != 0) goto bad;
    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0 || exchange(fd, &q) < 0 || fflush(stdout) != 0) {
        perror("wgksu-policy"); return 1;
    }
    return 0;
bad:
    fputs("wgksu-policy: invalid tether policy request\n", stderr); return 2;
}
#endif
