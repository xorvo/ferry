package com.xorvo.ferry.core

import org.bouncycastle.asn1.x500.X500Name
import org.bouncycastle.asn1.x509.BasicConstraints
import org.bouncycastle.asn1.x509.Extension
import org.bouncycastle.asn1.x509.GeneralName
import org.bouncycastle.asn1.x509.GeneralNames
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.jce.provider.BouncyCastleProvider
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext

/**
 * Persistent self-signed ECDSA P-256 TLS server identity stored in app-private storage.
 */
class FerryTlsIdentity private constructor(
    val sslContext: SSLContext,
    val certFp: String
) {
    companion object {
        private const val ALIAS = "ferry-server"
        private val STORE_PASSWORD = "ferry-local-tls-key".toCharArray()

        fun loadOrCreate(storageDir: File, deviceId: String): FerryTlsIdentity {
            storageDir.mkdirs()
            val p12File = File(storageDir, "ferry-tls-v2.p12")
            val ks = KeyStore.getInstance("PKCS12")

            if (p12File.exists()) {
                try {
                    FileInputStream(p12File).use { ks.load(it, STORE_PASSWORD) }
                    val cert = ks.getCertificate(ALIAS) as? X509Certificate
                    if (cert != null) {
                        return buildFromKeyStore(ks, cert)
                    }
                } catch (_: Exception) {
                    p12File.delete()
                }
            }

            // Generate a fresh ECDSA P-256 self-signed X.509 certificate
            val kpg = KeyPairGenerator.getInstance("EC")
            kpg.initialize(ECGenParameterSpec("secp256r1"), SecureRandom())
            val keyPair = kpg.generateKeyPair()

            val now = System.currentTimeMillis()
            val notBefore = Date(now - 86_400_000L)
            val notAfter = Date(now + 20L * 365L * 86_400_000L)
            val serial = BigInteger(128, SecureRandom()).abs().max(BigInteger.ONE)
            val subject = X500Name("CN=ferry-$deviceId.local")

            val builder = JcaX509v3CertificateBuilder(
                subject,
                serial,
                notBefore,
                notAfter,
                subject,
                keyPair.public
            )
            builder.addExtension(Extension.basicConstraints, true, BasicConstraints(false))
            val sans = GeneralNames(
                arrayOf(
                    GeneralName(GeneralName.dNSName, "localhost"),
                    GeneralName(GeneralName.dNSName, "ferry.local"),
                    GeneralName(GeneralName.iPAddress, "127.0.0.1")
                )
            )
            builder.addExtension(Extension.subjectAlternativeName, false, sans)

            val bcProvider = BouncyCastleProvider()
            val signer = JcaContentSignerBuilder("SHA256withECDSA")
                .setProvider(bcProvider)
                .build(keyPair.private)
            val holder = builder.build(signer)
            val cert = JcaX509CertificateConverter()
                .setProvider(bcProvider)
                .getCertificate(holder)

            ks.load(null, null)
            ks.setKeyEntry(ALIAS, keyPair.private, STORE_PASSWORD, arrayOf(cert))
            FileOutputStream(p12File).use { ks.store(it, STORE_PASSWORD) }

            return buildFromKeyStore(ks, cert)
        }

        private fun buildFromKeyStore(ks: KeyStore, cert: X509Certificate): FerryTlsIdentity {
            val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
            kmf.init(ks, STORE_PASSWORD)
            val ctx = try {
                SSLContext.getInstance("TLSv1.3")
            } catch (_: Exception) {
                SSLContext.getInstance("TLS")
            }
            ctx.init(kmf.keyManagers, null, SecureRandom())
            val fp = FerryCrypto.sha256Hex(cert.encoded)
            return FerryTlsIdentity(ctx, fp)
        }
    }
}
