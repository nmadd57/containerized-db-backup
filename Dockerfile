FROM alpine:3.22

RUN apk add --no-cache \
    postgresql17-client \
    mariadb-client \
    gzip \
    bash \
    age \
    rclone \
    sqlite \
    mongodb-tools \
    openssh-client \
    tzdata

COPY backup.sh /backup.sh
RUN chmod +x /backup.sh

VOLUME ["/backups"]

ENTRYPOINT ["/backup.sh"]
