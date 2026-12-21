FROM postgres:18.7-bookworm

USER root
RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 python3-venv curl ca-certificates \
    && python3 -m venv /opt/patroni \
    && /opt/patroni/bin/pip install --no-cache-dir 'patroni[kubernetes,psycopg3]==4.1.6' \
    && rm -rf /var/lib/apt/lists/*

ENV PATH="/opt/patroni/bin:${PATH}" \
    PGDATA=/var/lib/postgresql/18/docker
COPY entrypoint.sh /usr/local/bin/patroni-entrypoint.sh
RUN sed -i 's/\r$//' /usr/local/bin/patroni-entrypoint.sh \
    && chmod 0755 /usr/local/bin/patroni-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/patroni-entrypoint.sh"]
CMD ["patroni", "/etc/patroni/patroni.yml"]
