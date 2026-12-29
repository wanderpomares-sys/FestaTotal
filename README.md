# Festa Total

App para vender nas barracas de festas e eventos (quermesse, festa de igreja católica ou evangélica, motoclube, encontro de carros antigos, clube) sem fila de fichinha.

- **Visitante:** entra pelo link ou QR da festa, carrega crédito, compra kit com voucher, faz pedido na barraca, recebe senha e aviso de pronto, retira com QR em até 20 minutos (se não retirar, o valor volta para o crédito).
- **Organização:** cria a festa a partir de um modelo, define preços, manda o convite de cada barraca, acompanha o painel ao vivo, fecha o caixa por barraca e dá baixa nos vouchers na portaria.
- **Celular da barraca:** fila de pedidos (novos, preparando, prontos), leitura do QR com a câmera, entrega e baixa, aprovação da equipe.

Fase de teste: o Pix ainda é simulado e nenhum dinheiro é cobrado.

Banco: Supabase (projeto compartilhado), tabelas com prefixo `ft_` e funções `ft_*` em `supabase/`. Login com Google.
