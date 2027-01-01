FROM golang:1.27-alpine AS build
WORKDIR /src
COPY go.mod *.go open.html ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o /mudedit-relay .

FROM scratch
COPY --from=build /mudedit-relay /mudedit-relay
USER 65534:65534
ENTRYPOINT ["/mudedit-relay"]
CMD ["serve", "-listen", ":8787"]
