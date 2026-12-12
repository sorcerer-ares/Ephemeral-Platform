FROM nginx:alpine

# Copy static assets to default Nginx root
COPY html/ /usr/share/nginx/html/

# Expose HTTP port
EXPOSE 80

# Run nginx in foreground
CMD ["nginx", "-g", "daemon off;"]
