FROM node:22-alpine

WORKDIR /app

COPY package.json package-lock.json* ./
RUN npm ci --omit=dev || npm install --omit=dev

COPY src ./src

ENV BOORU_BRIDGE_HOST=0.0.0.0
ENV BOORU_BRIDGE_PORT=3100

EXPOSE 3100

CMD ["node", "src/server.js"]
