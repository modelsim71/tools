// SPDX-License-Identifier: GPL-2.0

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define SERVER_PORT1 12345
#define SERVER_PORT2 12346
#define TFO_LISTEN_QLEN 5

static volatile int cleanup_iptables = 0;
static volatile sig_atomic_t is_cleaning_up = 0;
static volatile int thread1_completed = 0;
static pthread_mutex_t completion_mutex = PTHREAD_MUTEX_INITIALIZER;

void cleanup_handler(void) {
  char cmd[256];

  if (is_cleaning_up)
    return;
  is_cleaning_up = 1;

  if (cleanup_iptables) {
    printf("\nCleanup, remove iptables rule...\n");
    sprintf(cmd,
            "iptables -D INPUT -p tcp -s 127.0.0.1 --dport %d --tcp-flags "
            "FIN,SYN,RST,PSH,ACK ACK -j DROP",
            SERVER_PORT1);
    printf("%s\n", cmd);
    system(cmd);
  }
}

void signal_handler(int signum) {
  printf("\nCaught signal %d (%s). Cleaning up before exit...", signum,
         strsignal(signum));
  cleanup_handler();
  signal(signum, SIG_DFL);
  raise(signum);
}

void *server_thread1_fn(void *arg) {
  int cfd = -1, sfd = -1;
  int opt = 1, qlen = TFO_LISTEN_QLEN;
  struct tcp_info info;
  socklen_t len = sizeof(info);
  struct sockaddr_in addr = {0}, new_addr = {0};
  struct sockaddr_in unspec = {.sin_family = AF_UNSPEC};

  sfd = socket(AF_INET, SOCK_STREAM, 0);
  if (sfd < 0) {
    fprintf(stderr, "Failed to create socket: %s\n", strerror(errno));
    goto out;
  }

  if (setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt)) < 0) {
    fprintf(stderr, "Failed to set SO_REUSEADDR: %s\n", strerror(errno));
    goto out;
  }

  if (setsockopt(sfd, IPPROTO_TCP, TCP_FASTOPEN, &qlen, sizeof(qlen)) < 0) {
    fprintf(stderr, "Failed to set TCP_FASTOPEN: %s\n", strerror(errno));
    goto out;
  }

  addr.sin_family = AF_INET;
  addr.sin_port = htons(SERVER_PORT1);
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

  if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
    fprintf(stderr, "Failed to bind: %s\n", strerror(errno));
    goto out;
  }

  printf("[Server1] Listening on port %d...\n", SERVER_PORT1);

  if (listen(sfd, 1) < 0) {
    fprintf(stderr, "Failed to listen: %s\n", strerror(errno));
    goto out;
  }

  printf("[Server1] Waiting to accept() TFO connection...\n");
  cfd = accept(sfd, NULL, NULL);
  if (cfd < 0) {
    fprintf(stderr, "Failed to accept: %s\n", strerror(errno));
    goto out;
  }

  printf("[Server1] Accept returned. Checking socket state...\n");
  if (getsockopt(cfd, IPPROTO_TCP, TCP_INFO, &info, &len) == 0) {
    printf("Socket state: %d (1=ESTABLISHED, 3=SYN_RECV, 7=CLOSE)\n",
           info.tcpi_state);
    if (info.tcpi_state != 3) {
      printf("[Server1] WARNING: Socket is not in SYN_RECV. iptables rule "
             "might have failed.\n");
      goto out;
    }
  }

  if (connect(cfd, (struct sockaddr *)&unspec, sizeof(unspec)) < 0) {
    fprintf(stderr, "Failed to connect: %s\n", strerror(errno));
    goto out;
  }

  new_addr.sin_family = AF_INET;
  new_addr.sin_port = htons(SERVER_PORT2);
  new_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  printf("[Server1] Reusing socket to connect() to a new destination "
         "(127.0.0.1:%d)...\n",
         SERVER_PORT2);

  if (connect(cfd, (struct sockaddr *)&new_addr, sizeof(new_addr)) < 0) {
    fprintf(stderr, "Failed to connect: %s\n", strerror(errno));
    goto out;
  }

  sleep(10);
out:
  printf("[Server1] Done.\n");

  pthread_mutex_lock(&completion_mutex);
  thread1_completed = 1;
  pthread_mutex_unlock(&completion_mutex);

  if (cfd >= 0)
    close(cfd);
  if (sfd >= 0)
    close(sfd);
  return NULL;
}

void *server_thread2_fn(void *arg) {
  int cfd = -1, sfd = -1;
  int opt = 1;
  fd_set readfds;
  struct timeval timeout = {0, 100000};
  struct sockaddr_in addr = {0};
  int ret;

  sfd = socket(AF_INET, SOCK_STREAM, 0);
  if (sfd < 0) {
    fprintf(stderr, "Failed to create socket2: %s\n", strerror(errno));
    return NULL;
  }

  if (setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt)) < 0) {
    fprintf(stderr, "Failed to set socket2 SO_REUSEADDR: %s\n",
            strerror(errno));
    goto out;
  }

  addr.sin_family = AF_INET;
  addr.sin_port = htons(SERVER_PORT2);
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

  if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
    fprintf(stderr, "Failed to bind socket2: %s\n", strerror(errno));
    goto out;
  }

  if (listen(sfd, 1) < 0) {
    fprintf(stderr, "Failed to listen socket2: %s\n", strerror(errno));
    goto out;
  }

  printf("[Server2] Listening on port %d...\n", SERVER_PORT2);

  while (1) {
    pthread_mutex_lock(&completion_mutex);
    if (thread1_completed) {
      pthread_mutex_unlock(&completion_mutex);
      goto out;
    }
    pthread_mutex_unlock(&completion_mutex);

    FD_ZERO(&readfds);
    FD_SET(sfd, &readfds);

    ret = select(sfd + 1, &readfds, NULL, NULL, &timeout);

    if (ret > 0 && FD_ISSET(sfd, &readfds)) {
      cfd = accept(sfd, NULL, NULL);
      if (cfd < 0) {
        fprintf(stderr, "[Server2] Failed to accept socket2: %s\n",
                strerror(errno));
      }
      goto out;
    } else if (ret == 0) {
      continue;
    } else {
      fprintf(stderr, "[Server2] Select error: %s\n", strerror(errno));
    }
  }

out:
  printf("[Server2] Done.\n");

  if (cfd >= 0)
    close(cfd);
  if (sfd >= 0)
    close(sfd);
  return NULL;
}

int main(void) {
  char cmd[256];
  pthread_t td1, td2;

  atexit(cleanup_handler);
  signal(SIGINT, signal_handler);
  signal(SIGTERM, signal_handler);

  printf("Reproducer: Clear tcp_sk(sk)->fastopen_rsk in tcp_disconnect()\n");

  printf("=== Enabling TFO and disabling TFO blackhole ===\n");
  system("sysctl -w net.ipv4.tcp_fastopen=3");
  system("sysctl -w net.ipv4.tcp_fastopen_blackhole_timeout_sec=0");

  printf("=== Setting iptables rule ===\n");
  sprintf(cmd,
          "iptables -I INPUT 1 -p tcp -s 127.0.0.1 --dport %d --tcp-flags "
          "FIN,SYN,RST,PSH,ACK ACK -j DROP",
          SERVER_PORT1);
  printf("%s\n", cmd);
  if (system(cmd) != 0) {
    fprintf(stderr, "Failed to set iptables rule, please to check\n");
    return 1;
  }
  cleanup_iptables = 1;

  if (pthread_create(&td1, NULL, server_thread1_fn, NULL) != 0)
    perror("Failed to create thread 1");

  if (pthread_create(&td2, NULL, server_thread2_fn, NULL) != 0)
    perror("Failed to create thread 2");

  if (pthread_join(td1, NULL) != 0)
    perror("Failed to join thread 1");

  if (pthread_join(td2, NULL) != 0)
    perror("Failed to join thread 2");

  printf("=== Track kernel warning ===\n");
  system("dmesg | egrep -i 'Call Trace' -C 20");

  return 0;
}
