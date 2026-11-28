FROM node:20-bookworm-slim
WORKDIR /app
COPY package*.json ./
RUN npm install --omit=dev
COPY server.js ./
ENV NODE_ENV=production
ENV HOST=0.0.0.0
ENV PORT=3000
ENV DATA_DIR=/data
RUN mkdir -p /data
EXPOSE 3000
VOLUME ["/data"]
CMD ["node","server.js"]
