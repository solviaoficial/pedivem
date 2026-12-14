package com.solvia.pedivem.pos

/** Para onde o pagamento da maquininha manda as mensagens e o resultado. */
interface PosSink {
    /** Mensagem de andamento ("Insira o cartão", "Digite a senha"...). */
    fun event(message: String)

    /** Fim do pagamento: aprovado ou não. */
    fun result(ref: String, ok: Boolean, message: String? = null, brand: String? = null, code: String? = null)
}
