package com.solvia.pedivem.pos

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri

/**
 * Pagamento na POS Android da Stone pelo deeplink do app de pagamento da Stone.
 * Ida:   payment-app://pay?amount=...&order_id=...&return_scheme=pedivempos
 * Volta: pedivempos://pay-response?code=0&brand=...&order_id=...
 */
class Pos(private val activity: Activity, private val sink: PosSink) {

    private val prefs = activity.getSharedPreferences("pedivem_pos", Context.MODE_PRIVATE)

    fun charge(ref: String, amountCents: Int, method: String, label: String) {
        val type = when (method) {
            "debito" -> "DEBIT"
            "pix" -> "PIX"
            else -> "CREDIT"
        }
        val b = Uri.Builder().scheme("payment-app").authority("pay")
            .appendQueryParameter("amount", amountCents.toString())
            .appendQueryParameter("order_id", ref)
            .appendQueryParameter("editable_amount", "0")
            .appendQueryParameter("return_scheme", "pedivempos")
            .appendQueryParameter("transaction_type", type)
        if (type == "CREDIT") {
            b.appendQueryParameter("installment_type", "NONE")
            b.appendQueryParameter("installment_count", "1")
        }
        prefs.edit().putString("stone_ref", ref).apply()
        try {
            activity.startActivity(Intent(Intent.ACTION_VIEW, b.build()))
        } catch (e: ActivityNotFoundException) {
            prefs.edit().remove("stone_ref").apply()
            sink.result(ref, false, "Não achei o app de pagamento da Stone nesta maquininha.")
        }
    }

    fun handleIntent(intent: Intent?): Boolean {
        val d = intent?.data ?: return false
        if (d.scheme != "pedivempos" || d.host != "pay-response") return false
        val ref = d.getQueryParameter("order_id")?.takeIf { it.isNotBlank() }
            ?: prefs.getString("stone_ref", null) ?: return true
        prefs.edit().remove("stone_ref").apply()
        if (d.getQueryParameter("code") == "0") {
            sink.result(ref, true, null, d.getQueryParameter("brand"), d.getQueryParameter("authorization_code"))
        } else {
            sink.result(ref, false, d.getQueryParameter("message") ?: "Pagamento não aprovado ou cancelado.")
        }
        intent.data = null
        return true
    }
}
