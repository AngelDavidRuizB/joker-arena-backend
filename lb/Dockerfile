# JokerArena P4 · Load Balancer (nginx, usuario no root, puerto 9000)
FROM nginx:1.27-alpine
COPY nginx.conf /etc/nginx/nginx.conf
USER nginx
EXPOSE 9000
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=5 \
  CMD wget -qO- http://127.0.0.1:9000/health >/dev/null || exit 1
CMD ["nginx", "-g", "daemon off;"]
