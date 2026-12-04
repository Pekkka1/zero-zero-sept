# 007 – Zéro, zéro, sept

Jeu de récré en version web : solo contre IA (facile, moyen, extrême), à deux sur le même écran, et duel en ligne entre amis : les deux joueurs tapent le même code.
Secours sans serveur : échange de deux codes.
Le classé (Elo, pièces, boutique) arrive bientôt : il ne fonctionne pour l instant que sur la page claude.ai du jeu.

Le duel en ligne utilise PeerJS (MIT, https://peerjs.com) et son relais public gratuit pour mettre les deux joueurs en relation ; les coups passent ensuite directement entre les navigateurs.
