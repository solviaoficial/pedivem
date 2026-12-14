package com.solvia.pedivem.pos

import android.app.Activity
import android.content.Intent
import br.com.uol.pagseguro.plugpagservice.wrapper.PlugPag
import br.com.uol.pagseguro.plugpagservice.wrapper.PlugPagEventData
import br.com.uol.pagseguro.plugpagservice.wrapper.PlugPagEventListener
import br.com.uol.pagseguro.plugpagservice.wrapper.PlugPagPaymentData
import java.util.concurrent.Executors

/** Pagamento na Moderninha Smart (PagBank) pelo PlugPagServiceWrapper oficial. */
class Pos(activity: Activity, private val sink: PosSink) {

    private val plugPag by lazy { PlugPag(activity.applicationContext) }
    private val worker = Executors.newSingleThreadExecutor()
    @Volatile private var busy = false

    fun charge(ref: String, amountCents: Int, method: String, label: String) {
        if (busy) {
            sink.result(ref, false, "Já tem um pagamento em andamento na maquininha.")
            return
        }
        busy = true
        worker.execute {
            try {
                plugPag.setEventListener(object : PlugPagEventListener {
                    override fun onEvent(data: PlugPagEventData) {
                        val m = data.customMessage
                        if (!m.isNullOrBlank()) sink.event(m)
                    }
                })
                val type = when (method) {
                    "debito" -> PlugPag.TYPE_DEBITO
                    "pix" -> PlugPag.TYPE_PIX
                    else -> PlugPag.TYPE_CREDITO
                }
                val data = PlugPagPaymentData(
                    type, amountCents, PlugPag.INSTALLMENT_TYPE_A_VISTA, 1, ref, true
                )
                val r = plugPag.doPayment(data)
                if (r.result == PlugPag.RET_OK) {
                    sink.result(ref, true, null, r.cardBrand, r.transactionCode)
                } else {
                    val msg = r.message?.takeIf { it.isNotBlank() } ?: "Pagamento não aprovado."
                    sink.result(ref, false, if (r.errorCode.isNullOrBlank()) msg else "$msg (${r.errorCode})")
                }
            } catch (e: Exception) {
                sink.result(ref, false, e.message ?: "Erro ao falar com a maquininha.")
            } finally {
                busy = false
            }
        }
    }

    /** No PagBank o resultado volta direto do doPayment, não por link. */
    fun handleIntent(intent: Intent?): Boolean = false
}
