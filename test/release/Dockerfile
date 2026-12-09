FROM postgres:18.6-alpine
ARG MIGRATIONS
ARG IS_HEALTHY=true
ENV IS_HEALTHY=$IS_HEALTHY
COPY migrate.sh /usr/local/bin/migrate
COPY migrations/ /all-migrations/
RUN mkdir /migrations && for name in $MIGRATIONS; do cp /all-migrations/$name.* /migrations/; done
CMD ["sh", "-c", "[ \"$IS_HEALTHY\" = true ] && touch /tmp/healthy; exec sleep infinity"]
