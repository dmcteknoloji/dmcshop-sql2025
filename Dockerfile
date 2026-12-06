# DMCShop.Web container imaji. Baglam: depo koku.
#   docker build -t dmcshop-web .
# SQL Server ve Ollama imajin icinde DEGIL. Baglanti dizesi calisma aninda verilir:
#   -e ConnectionStrings__DMCShop="Server=...;Database=dmcshop;User Id=dmcshop_web;Password=...;Encrypt=true"
#   -e Provider__Ollama__Endpoint="http://<ollama>:11434"
# appsettings.json public depoda ve yer tutucu parola tasiyor, imaj onunla
# SQL'e baglanamaz. Bu bilerek boyle.

FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY global.json Directory.Build.props Directory.Packages.props ./
COPY app ./app
# Web projesi calisma aninda sql/2*.sql dosyalarini okuyor (LinkBase sql-snippets)
COPY sql ./sql
RUN dotnet publish app/src/DMCShop.Web/DMCShop.Web.csproj -c Release -o /out --nologo -p:UseAppHost=false

FROM mcr.microsoft.com/dotnet/aspnet:10.0 AS runtime
WORKDIR /app
COPY --from=build /out .

# Konteyner icinde 80 yerine 8080 (root olmayan kullanici 1024 alti portu acamaz).
# Ingress TLS'i sonlandirir. X-Forwarded-Proto/For okunmazsa istemci adresi ve sema
# yanlis gorunur, bu yuzden ForwardedHeaders acik.
ENV ASPNETCORE_HTTP_PORTS=8080 \
    ASPNETCORE_ENVIRONMENT=Production \
    ASPNETCORE_FORWARDEDHEADERS_ENABLED=true

# Birden fazla replika varsa anahtar halkasi ortak bir dizinde tutulmali, yoksa bir
# replikanin urettigi antiforgery ve cerez baska replikada gecersiz olur. Ortak
# dizin DataProtection__KeysPath ile verilir (docs/09-container-apps-pilot.md).

EXPOSE 8080
USER app
ENTRYPOINT ["dotnet", "DMCShop.Web.dll"]
