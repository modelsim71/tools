#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define SERVER_IP "127.0.0.1"
#define SERVER_PORT 12345
#define CLIENT_PORT 54321

#ifndef TCP_FASTOPEN
#define TCP_FASTOPEN 23
#endif

int main(void) {
  int fd;
  const char tfo_data = 'X';
  struct sockaddr_in saddr, caddr;

  fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    perror("socket");
    return 1;
  }

  caddr = (struct sockaddr_in){
      .sin_family = AF_INET,
      .sin_port = htons(CLIENT_PORT),
      .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
  };
  if (bind(fd, (struct sockaddr *)&caddr, sizeof(caddr)) < 0) {
    perror("bind");
    close(fd);
    return 1;
  }

  saddr = (struct sockaddr_in){
      .sin_family = AF_INET,
      .sin_port = htons(SERVER_PORT),
  };
  if (inet_pton(AF_INET, SERVER_IP, &saddr.sin_addr) <= 0) {
    fprintf(stderr, "Invalid IP: %s\n", SERVER_IP);
    close(fd);
    return 1;
  }

  printf("[Client] Sending TFO data via sendto(MSG_FASTOPEN)...\n");

  ssize_t sent = sendto(fd, &tfo_data, 1, MSG_FASTOPEN,
                        (struct sockaddr *)&saddr, sizeof(saddr));
  if (sent < 0) {
    perror("sendto MSG_FASTOPEN failed");
    close(fd);
    return 1;
  }
  printf("[Client] TFO data sent (%zd bytes)\n", sent);

  printf("[Client] Waiting 5 seconds for server to accept()...\n");
  sleep(5);

  close(fd);
  printf("[Client] Done.\n");
  return 0;
}
