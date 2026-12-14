# Pedivem · site estático servido por nginx (usado pelo EasyPanel)
FROM nginx:1.27-alpine
RUN rm -f /etc/nginx/conf.d/default.conf
COPY nginx.conf /etc/nginx/conf.d/pedivem.conf
COPY . /usr/share/nginx/html
RUN rm -rf /usr/share/nginx/html/supabase /usr/share/nginx/html/pos-app /usr/share/nginx/html/.github /usr/share/nginx/html/Dockerfile /usr/share/nginx/html/nginx.conf /usr/share/nginx/html/.git
EXPOSE 80
HEALTHCHECK --interval=30s --timeout=3s CMD wget -qO- http://127.0.0.1/healthz || exit 1
