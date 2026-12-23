package com.mulian.tv

import android.content.Context
import android.util.AttributeSet
import android.view.SurfaceView
import kotlin.math.min

class AspectSurfaceView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
) : SurfaceView(context, attrs) {
    private var videoWidth = 16
    private var videoHeight = 9

    fun setVideoSize(width: Int, height: Int) {
        if (width <= 0 || height <= 0) return
        if (videoWidth == width && videoHeight == height) return
        videoWidth = width
        videoHeight = height
        holder.setFixedSize(width, height)
        requestLayout()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val maxW = MeasureSpec.getSize(widthMeasureSpec)
        val maxH = MeasureSpec.getSize(heightMeasureSpec)
        if (maxW == 0 || maxH == 0) {
            super.onMeasure(widthMeasureSpec, heightMeasureSpec)
            return
        }
        val scale = min(maxW.toFloat() / videoWidth, maxH.toFloat() / videoHeight)
        val w = (videoWidth * scale).toInt().coerceAtLeast(1)
        val h = (videoHeight * scale).toInt().coerceAtLeast(1)
        setMeasuredDimension(w, h)
    }
}
