# ---- build stage: full SDK ----
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY MiniErp.Api/MiniErp.Api.csproj MiniErp.Api/
RUN dotnet restore MiniErp.Api/MiniErp.Api.csproj
COPY . .
RUN dotnet publish MiniErp.Api/MiniErp.Api.csproj -c Release -o /app/publish --no-restore

# ---- runtime stage: small ASP.NET image ----
FROM mcr.microsoft.com/dotnet/aspnet:10.0 AS runtime
WORKDIR /app
# Apply OS security updates released after the base image was built (e.g. glibc CVE-2026-136270).
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/*
COPY --from=build /app/publish .
RUN mkdir -p /data/documents && chown $APP_UID:$APP_UID /data/documents
USER $APP_UID
EXPOSE 8080
ENTRYPOINT ["dotnet", "MiniErp.Api.dll"]