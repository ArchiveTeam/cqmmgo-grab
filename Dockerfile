FROM atdr.meo.ws/archiveteam/grab-base:nss AS runtime

FROM scratch AS warrior
COPY --from=runtime /grab /grab

FROM runtime
