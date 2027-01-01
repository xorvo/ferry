package com.xorvo.ferry.ui

import android.graphics.Bitmap
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Computer
import androidx.compose.material.icons.rounded.Dns
import androidx.compose.material.icons.rounded.Info
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material.icons.rounded.PhoneIphone
import androidx.compose.material.icons.rounded.Warning
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.xorvo.ferry.core.FerryPeer
import com.xorvo.ferry.core.PeerAccessState
import kotlinx.coroutines.delay
import java.util.UUID

data class FerryToast(
    val kind: Kind,
    val message: String,
    val actionLabel: String? = null,
    val onAction: (() -> Unit)? = null,
    val id: String = UUID.randomUUID().toString()
) {
    enum class Kind { SUCCESS, INFO, ERROR }
}

/**
 * Non-blocking compact status bar anchored cleanly above the bottom NavigationBar.
 * Automatically dismisses so it never covers device cards or stays stuck.
 */
@Composable
fun FerryStatusBarHost(
    toast: FerryToast?,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier
) {
    LaunchedEffect(toast?.id) {
        if (toast == null) return@LaunchedEffect
        val ms = when (toast.kind) {
            FerryToast.Kind.INFO -> if (toast.actionLabel != null) 4000L else 2400L
            FerryToast.Kind.SUCCESS -> 3000L
            FerryToast.Kind.ERROR -> if (toast.actionLabel != null) 6000L else 4200L
        }
        delay(ms)
        onDismiss()
    }

    AnimatedVisibility(
        visible = toast != null,
        enter = slideInVertically { it / 2 } + fadeIn(),
        exit = slideOutVertically { it / 2 } + fadeOut(),
        modifier = modifier
    ) {
        toast?.let { active ->
            val icon = when (active.kind) {
                FerryToast.Kind.SUCCESS -> Icons.Rounded.CheckCircle
                FerryToast.Kind.INFO -> Icons.Rounded.Info
                FerryToast.Kind.ERROR -> Icons.Rounded.Warning
            }
            val accent = when (active.kind) {
                FerryToast.Kind.SUCCESS -> FerryColors.Lime
                FerryToast.Kind.INFO -> FerryColors.Cyan
                FerryToast.Kind.ERROR -> FerryColors.Amber
            }
            val bg = when (active.kind) {
                FerryToast.Kind.SUCCESS -> Color(0xFF172114)
                FerryToast.Kind.INFO -> Color(0xFF122126)
                FerryToast.Kind.ERROR -> Color(0xFF331814)
            }

            Surface(
                color = bg,
                shape = RoundedCornerShape(14.dp),
                border = BorderStroke(1.dp, accent.copy(alpha = 0.4f)),
                shadowElevation = 6.dp,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 14.dp, vertical = 8.dp)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.padding(start = 14.dp, end = 6.dp, top = 8.dp, bottom = 8.dp)
                ) {
                    Icon(icon, contentDescription = null, tint = accent, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(10.dp))
                    Text(
                        text = active.message,
                        color = FerryColors.Ink,
                        fontSize = 13.5.sp,
                        fontWeight = FontWeight.Medium,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f)
                    )
                    if (active.actionLabel != null && active.onAction != null) {
                        TextButton(
                            onClick = {
                                onDismiss()
                                active.onAction.invoke()
                            }
                        ) {
                            Text(active.actionLabel, color = FerryColors.Lime, fontWeight = FontWeight.Bold)
                        }
                    }
                    IconButton(onClick = onDismiss, modifier = Modifier.size(30.dp)) {
                        Icon(
                            Icons.Rounded.Close,
                            contentDescription = "Dismiss",
                            tint = FerryColors.Sub,
                            modifier = Modifier.size(16.dp)
                        )
                    }
                }
            }
        }
    }
}

@Composable
fun FerryPeerAvatar(peer: FerryPeer, isSelected: Boolean) {
    val accent = if (peer.accessState == PeerAccessState.LOCKED) FerryColors.Amber else FerryColors.Lime
    val icon = when (peer.platform.lowercase()) {
        "macos" -> Icons.Rounded.Computer
        "linux" -> Icons.Rounded.Dns
        "ios" -> Icons.Rounded.PhoneIphone
        "android" -> Icons.Rounded.PhoneAndroid
        else -> Icons.Rounded.Laptop
    }
    val statusDot = when {
        !peer.online -> Color.Gray.copy(alpha = 0.6f)
        peer.accessState == PeerAccessState.TRUSTED -> FerryColors.Lime
        peer.accessState == PeerAccessState.LOCKED -> FerryColors.Amber
        else -> FerryColors.Cyan
    }

    Box(modifier = Modifier.size(46.dp)) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .size(44.dp)
                .clip(RoundedCornerShape(13.dp))
                .background(if (isSelected) accent.copy(alpha = 0.18f) else Color.White.copy(alpha = 0.06f))
                .border(
                    1.dp,
                    if (isSelected) accent.copy(alpha = 0.6f) else FerryColors.Hairline,
                    RoundedCornerShape(13.dp)
                )
        ) {
            Icon(
                imageVector = icon,
                contentDescription = peer.platform,
                tint = if (peer.online) (if (isSelected) accent else FerryColors.Ink) else FerryColors.Sub,
                modifier = Modifier.size(21.dp)
            )
        }
        Box(
            modifier = Modifier
                .align(Alignment.BottomEnd)
                .size(12.dp)
                .clip(CircleShape)
                .background(FerryColors.Canvas)
                .padding(2.dp)
                .clip(CircleShape)
                .background(statusDot)
        )
    }
}

@Composable
fun FerryProgressCard(
    title: String,
    subtitle: String,
    fraction: Float,
    detailLeft: String,
    detailRight: String?,
    onCancel: (() -> Unit)? = null
) {
    Surface(
        color = FerryColors.SurfaceElevated,
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(1.dp, FerryColors.Lime.copy(alpha = 0.3f)),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(14.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = title,
                        color = FerryColors.Ink,
                        fontWeight = FontWeight.SemiBold,
                        fontSize = 14.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                    Text(
                        text = subtitle,
                        color = FerryColors.Sub,
                        fontSize = 12.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                Spacer(Modifier.width(8.dp))
                Text(
                    text = "${(fraction * 100f).toInt()}%",
                    color = FerryColors.Lime,
                    fontWeight = FontWeight.Bold,
                    fontSize = 14.sp
                )
                if (onCancel != null) {
                    IconButton(onClick = onCancel, modifier = Modifier.size(32.dp)) {
                        Icon(
                            Icons.Rounded.Close,
                            contentDescription = "Cancel transfer",
                            tint = FerryColors.Sub,
                            modifier = Modifier.size(18.dp)
                        )
                    }
                }
            }
            Spacer(Modifier.height(10.dp))
            LinearProgressIndicator(
                progress = { fraction.coerceIn(0f, 1f) },
                color = FerryColors.Lime,
                trackColor = Color.White.copy(alpha = 0.1f),
                strokeCap = StrokeCap.Round,
                modifier = Modifier
                    .fillMaxWidth()
                    .height(6.dp)
                    .clip(CircleShape)
            )
            Spacer(Modifier.height(8.dp))
            Row(
                horizontalArrangement = Arrangement.SpaceBetween,
                modifier = Modifier.fillMaxWidth()
            ) {
                Text(detailLeft, color = FerryColors.Sub, fontSize = 11.5.sp)
                if (!detailRight.isNullOrBlank()) {
                    Text(detailRight, color = FerryColors.Sub, fontSize = 11.5.sp)
                }
            }
        }
    }
}

@Composable
fun SectionHeader(title: String, trailing: String? = null) {
    Row(
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 4.dp)
    ) {
        Text(
            text = title.uppercase(),
            color = FerryColors.Sub,
            fontSize = 11.5.sp,
            fontWeight = FontWeight.SemiBold,
            letterSpacing = 0.7.sp
        )
        if (trailing != null) {
            Text(
                text = trailing,
                color = FerryColors.Sub.copy(alpha = 0.85f),
                fontSize = 11.sp
            )
        }
    }
}

object QrCodeRenderer {
    fun render(content: String, sizePx: Int = 512): Bitmap? = runCatching {
        val hints = mapOf(EncodeHintType.MARGIN to 1)
        val matrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, sizePx, sizePx, hints)
        val bmp = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        for (y in 0 until sizePx) {
            for (x in 0 until sizePx) {
                bmp.setPixel(x, y, if (matrix[x, y]) android.graphics.Color.BLACK else android.graphics.Color.WHITE)
            }
        }
        bmp
    }.getOrNull()
}
