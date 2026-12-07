ICONV_VERSION = ENV["TINYTDS_ICONV_VERSION"] || "1.19.1"
ICONV_SOURCE_URI = "http://ftp.gnu.org/pub/gnu/libiconv/libiconv-#{ICONV_VERSION}.tar.gz"

OPENSSL_VERSION = ENV["TINYTDS_OPENSSL_VERSION"] || "4.1.1"
OPENSSL_SOURCE_URI = "https://www.openssl.org/source/openssl-#{OPENSSL_VERSION}.tar.gz"

FREETDS_VERSION = ENV["TINYTDS_FREETDS_VERSION"] || "1.6.7"
FREETDS_SOURCE_URI = "https://www.freetds.org/files/stable/freetds-#{FREETDS_VERSION}.tar.gz"
