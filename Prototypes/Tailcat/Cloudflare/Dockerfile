FROM --platform=$BUILDPLATFORM golang:1.27.2 AS build
ARG TARGETARCH
WORKDIR /src
COPY peer/go.mod peer/go.sum ./
RUN go mod download
COPY peer/main.go peer/privileges_linux.go peer/privileges_other.go ./
RUN --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH go build -trimpath -ldflags="-s -w" -o /phone-home .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /phone-home /phone-home
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/phone-home", "worker"]
