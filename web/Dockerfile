FROM node:24.22.2-alpine@sha256:8a32c8cf649a49915a66e81e7a609223c708d0adabf288ee3f4077d765542f85 AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci
COPY . .
RUN npm run build

# Runs as the unprivileged nginx user, on port 8080 for HTTP and 8443 for HTTPS.
FROM nginxinc/nginx-unprivileged:1.30.6-alpine@sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03
# The openssl tool makes the self-signed certificate on first start, in a directory the nginx user owns, so a volume
# mounted there starts out writable by it.
USER root
RUN apk add --no-cache openssl && install -d -o 101 -g 101 -m 700 /etc/nginx/tls
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY nginx-app.conf /etc/nginx/app.conf
COPY --chmod=0755 docker/40-tls-certificate.sh /docker-entrypoint.d/
COPY --from=build /app/dist /usr/share/nginx/html
USER 101
